// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISponsor, PaymentContext, Call} from "./interfaces/ISponsor.sol";
import {ISponsorRegistry} from "./interfaces/ISponsorRegistry.sol";

/// @title PolicySponsor — a reusable, safe-by-default sponsorship policy module for Pharos
///        native sponsored transactions (EIP-2718 type 0x53).
/// @notice Deploy once, configure the policy in one call, and any 0x53 transaction that names
///         this contract as `payer` is admitted or refused on chain by `willPay`, under rules
///         the operator controls:
///
///         - target allowlist (empty by default: everything is refused until configured);
///         - optional per-target function-selector allowlist;
///         - a per-transaction gas cap and a max-fee-per-gas cap;
///         - a per-sender fee budget per period and a global fee budget per period, charged
///           at the worst case `gasLimit * maxFeePerGas` when a request is accepted (the
///           registry settles only the gas actually used, which is never more);
///         - a circuit breaker (`paused`) that refuses everything while on;
///         - no sponsored value transfer unless the owner explicitly allows it.
///
/// @dev Decision reporting. An accepted request emits `SponsorshipApproved` and updates the
///      budget accounting; both survive even if the transaction body later reverts, which is
///      exactly what the boundary-C case needs (a reverting body still consumes quota). A
///      refused request reverts with `Denied(reason)`: the protocol rolls back the whole
///      authorization frame of a refused request, so a rejection event could never be observed
///      on chain — a revert reason can, by replaying the call, and `checkPolicy` exposes the
///      same decision (plus the reason) as a view for off-chain tooling.
///      `willPay` performs no external calls and no loops, so its cost is small and bounded.
contract PolicySponsor is ISponsor {
    // ------------------------------------------------------------------ types

    enum DenyReason {
        None,
        Paused,
        SenderMismatch,
        WrongChain,
        NotSingleCall,
        ValueNotAllowed,
        TargetNotAllowed,
        SelectorNotAllowed,
        GasCapExceeded,
        FeeCapExceeded,
        SenderBudgetExceeded,
        GlobalBudgetExceeded
    }

    error Denied(DenyReason reason);
    error NotOwner();
    error ZeroAddress();

    // ------------------------------------------------------------------ events

    event SponsorshipApproved(
        address indexed sender,
        address indexed target,
        bytes4 selector,
        uint64 gasLimit,
        uint256 maxFeePerGas,
        uint256 reservedWei
    );
    event PolicyConfigured(
        uint64 maxGasPerTx, uint256 maxFeePerGasCap, uint256 senderBudgetWei, uint256 globalBudgetWei, uint256 periodSeconds
    );
    event TargetAllowed(address indexed target, bool allowed);
    event SelectorRestrictionSet(address indexed target, bool restricted);
    event SelectorAllowed(address indexed target, bytes4 selector, bool allowed);
    event ValuePolicySet(bool allowValue);
    event PausedSet(bool paused);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event VaultFunded(uint256 amountWei);
    event VaultMaxGasPriceSet(uint256 maxGasPriceWei);
    event VaultWithdrawalRequested(uint256 amountWei);
    event VaultWithdrawalClaimed();
    event FundsWithdrawn(address indexed to, uint256 amountWei);

    // ------------------------------------------------------------------ state

    address public owner;
    ISponsorRegistry public immutable registry;

    bool public paused;
    bool public allowValue;

    uint64 public maxGasPerTx;
    uint256 public maxFeePerGasCap;
    uint256 public senderBudgetWei;
    uint256 public globalBudgetWei;
    uint256 public periodSeconds;

    mapping(address => bool) public allowedTarget;
    mapping(address => bool) public selectorRestricted;
    mapping(address => mapping(bytes4 => bool)) public allowedSelector;

    mapping(address => uint256) public senderSpentWei;
    mapping(address => uint256) public senderPeriodStart;
    mapping(address => uint256) public senderTxCount;
    uint256 public globalSpentWei;
    uint256 public globalPeriodStart;

    // ------------------------------------------------------------------ setup

    /// @notice The module ships closed: no target is allowlisted and every cap and budget is
    ///         zero, so `willPay` refuses everything until the owner configures a policy.
    constructor(address registry_) {
        if (registry_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        registry = ISponsorRegistry(registry_);
        globalPeriodStart = block.timestamp;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    receive() external payable {}

    // ------------------------------------------------------------------ ISponsor

    /// @inheritdoc ISponsor
    /// @dev Called by the node with the transaction sender as `msg.sender`. Returns the
    ///      canonical `true` only for requests the policy accepts; reverts `Denied(reason)`
    ///      for every refusal, so the reason is recoverable by replaying the call.
    function willPay(PaymentContext calldata ctx) external override returns (bool willing) {
        (DenyReason reason, uint256 reservedWei) = _evaluate(ctx);
        if (reason != DenyReason.None) revert Denied(reason);

        _charge(ctx.sender, reservedWei);
        Call calldata call = ctx.calls[0];
        emit SponsorshipApproved(
            ctx.sender, call.to, _selectorOf(call.data), ctx.gasLimit, ctx.maxFeePerGas, reservedWei
        );
        return true;
    }

    /// @notice The same decision `willPay` would take, without changing state: `ok` plus the
    ///         deny reason (`None` when the request would be accepted) and the worst-case fee
    ///         that acceptance would reserve. For preflight checks in wallets and CLIs.
    function checkPolicy(PaymentContext calldata ctx)
        external
        view
        returns (bool ok, DenyReason reason, uint256 reservedWei)
    {
        (reason, reservedWei) = _evaluate(ctx);
        return (reason == DenyReason.None, reason, reservedWei);
    }

    /// @notice ERC-165 probe answers the SponsorRegistry requires from a contract payer before
    ///         it accepts a vault deposit: ERC-165 itself and the ISponsor id (the `willPay`
    ///         selector, 0x1e0cf379) are supported; 0xffffffff and everything else are not.
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x01ffc9a7 || interfaceId == 0x1e0cf379;
    }

    // ------------------------------------------------------------------ policy evaluation

    function _evaluate(PaymentContext calldata ctx) internal view returns (DenyReason reason, uint256 reservedWei) {
        if (paused) return (DenyReason.Paused, 0);
        if (msg.sender != ctx.sender) return (DenyReason.SenderMismatch, 0);
        if (ctx.chainId != block.chainid) return (DenyReason.WrongChain, 0);
        if (ctx.calls.length != 1) return (DenyReason.NotSingleCall, 0);

        Call calldata call = ctx.calls[0];
        if (call.value != 0 && !allowValue) return (DenyReason.ValueNotAllowed, 0);
        if (!allowedTarget[call.to]) return (DenyReason.TargetNotAllowed, 0);
        if (selectorRestricted[call.to]) {
            if (call.data.length < 4 || !allowedSelector[call.to][_selectorOf(call.data)]) {
                return (DenyReason.SelectorNotAllowed, 0);
            }
        }
        if (ctx.gasLimit > maxGasPerTx) return (DenyReason.GasCapExceeded, 0);
        if (ctx.maxFeePerGas > maxFeePerGasCap) return (DenyReason.FeeCapExceeded, 0);

        reservedWei = uint256(ctx.gasLimit) * ctx.maxFeePerGas;
        if (_senderSpentNow(ctx.sender) + reservedWei > senderBudgetWei) {
            return (DenyReason.SenderBudgetExceeded, 0);
        }
        if (_globalSpentNow() + reservedWei > globalBudgetWei) {
            return (DenyReason.GlobalBudgetExceeded, 0);
        }
        return (DenyReason.None, reservedWei);
    }

    function _selectorOf(bytes calldata data) internal pure returns (bytes4) {
        if (data.length < 4) return bytes4(0);
        return bytes4(data[:4]);
    }

    function _senderSpentNow(address sender) internal view returns (uint256) {
        if (periodSeconds != 0 && block.timestamp >= senderPeriodStart[sender] + periodSeconds) return 0;
        return senderSpentWei[sender];
    }

    function _globalSpentNow() internal view returns (uint256) {
        if (periodSeconds != 0 && block.timestamp >= globalPeriodStart + periodSeconds) return 0;
        return globalSpentWei;
    }

    function _charge(address sender, uint256 reservedWei) internal {
        if (periodSeconds != 0) {
            if (block.timestamp >= senderPeriodStart[sender] + periodSeconds) {
                senderPeriodStart[sender] = block.timestamp;
                senderSpentWei[sender] = 0;
            }
            if (block.timestamp >= globalPeriodStart + periodSeconds) {
                globalPeriodStart = block.timestamp;
                globalSpentWei = 0;
            }
        }
        senderSpentWei[sender] += reservedWei;
        senderTxCount[sender] += 1;
        globalSpentWei += reservedWei;
    }

    // ------------------------------------------------------------------ owner: policy

    /// @notice Set every numeric policy knob in one call — the "configure once" step that,
    ///         together with the target allowlist, turns a fresh deployment into a working
    ///         sponsor. Budgets are worst-case fee reservations (wei) per period.
    function configure(
        uint64 maxGasPerTx_,
        uint256 maxFeePerGasCap_,
        uint256 senderBudgetWei_,
        uint256 globalBudgetWei_,
        uint256 periodSeconds_
    ) external onlyOwner {
        maxGasPerTx = maxGasPerTx_;
        maxFeePerGasCap = maxFeePerGasCap_;
        senderBudgetWei = senderBudgetWei_;
        globalBudgetWei = globalBudgetWei_;
        periodSeconds = periodSeconds_;
        emit PolicyConfigured(maxGasPerTx_, maxFeePerGasCap_, senderBudgetWei_, globalBudgetWei_, periodSeconds_);
    }

    function setTargetAllowed(address target, bool allowed) external onlyOwner {
        allowedTarget[target] = allowed;
        emit TargetAllowed(target, allowed);
    }

    function setSelectorRestricted(address target, bool restricted) external onlyOwner {
        selectorRestricted[target] = restricted;
        emit SelectorRestrictionSet(target, restricted);
    }

    function setSelectorAllowed(address target, bytes4 selector, bool allowed) external onlyOwner {
        allowedSelector[target][selector] = allowed;
        emit SelectorAllowed(target, selector, allowed);
    }

    function setAllowValue(bool allowValue_) external onlyOwner {
        allowValue = allowValue_;
        emit ValuePolicySet(allowValue_);
    }

    /// @notice Circuit breaker: while paused, `willPay` refuses every request.
    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ------------------------------------------------------------------ owner: vault

    /// @notice Lock PHRS into this contract's SponsorRegistry vault. The registry probes this
    ///         contract with ERC-165 before accepting the deposit. Note the protocol funding
    ///         rule: the node only admits sponsored transactions whose payer vault holds at
    ///         least the water level `1000 * 20,000,000 * maxGasPrice` (20 PHRS at the
    ///         minimum usable max gas price of 1 gwei).
    function fundVault() external payable onlyOwner {
        registry.lock{value: msg.value}();
        emit VaultFunded(msg.value);
    }

    /// @notice Set this payer's vault max gas price in the registry.
    function setVaultMaxGasPrice(uint256 maxGasPriceWei) external onlyOwner {
        registry.setMaxGasPrice(maxGasPriceWei);
        emit VaultMaxGasPriceSet(maxGasPriceWei);
    }

    /// @notice Request withdrawal of the full locked balance (the registry only supports
    ///         full-balance withdrawals; the funds become claimable 256 blocks later).
    function requestVaultWithdrawal() external onlyOwner {
        uint256 amount = registry.lockedBalanceOf(address(this));
        registry.withdraw(amount);
        emit VaultWithdrawalRequested(amount);
    }

    function claimVaultWithdrawal() external onlyOwner {
        registry.claim();
        emit VaultWithdrawalClaimed();
    }

    /// @notice Move PHRS held by this contract (e.g. a claimed vault withdrawal) to the owner.
    function withdrawFunds(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = address(this).balance;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "transfer failed");
        emit FundsWithdrawn(to, amount);
    }
}
