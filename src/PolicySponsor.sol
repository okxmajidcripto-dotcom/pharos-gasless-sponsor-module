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
///         - a per-sender fee budget, charged at the worst case
///           `gasLimit * maxFeePerGas` when a request is accepted (the registry settles
///           only the gas actually used, which is never more);
///         - a circuit breaker (`paused`) that refuses everything while on;
///         - no sponsored value transfer unless the owner explicitly allows it.
///
/// @dev Atlantic v0.19.0 `willPay` rules (organizer review, 14 Dec 2026):
///      - Deterministic: `willPay` reads no `block.timestamp`, `block.number` or
///        `blockhash` and makes no external calls, so every node reaches the same
///        decision for a given context and contract state. There is therefore no
///        time-period budget reset; the per-sender budget is a lifetime budget the
///        owner can raise with `configure`.
///      - No serialisation: the only slots `willPay` writes are the sender's own
///        `senderSpentWei` / `senderTxCount` mapping entries. Different senders
///        write different slots, so sponsored transactions stay parallel; there is
///        no global counter or global budget slot written on approval.
///      - Decline by returning `false`, never by reverting. `checkPolicy` exposes
///        the same decision plus the deny reason as a view for off-chain tooling.
///      An accepted request emits `SponsorshipApproved` and updates the per-sender
///      accounting; both survive even if the transaction body later reverts, which
///      is exactly what the boundary-C case needs (a reverting body still consumes
///      quota).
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
        SenderBudgetExceeded
    }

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
    event PolicyConfigured(uint64 maxGasPerTx, uint256 maxFeePerGasCap, uint256 senderBudgetWei);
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
    /// @notice Lifetime worst-case reservation budget per sender (wei). No period
    ///         reset: a reset would need a clock read inside `willPay`.
    uint256 public senderBudgetWei;

    mapping(address => bool) public allowedTarget;
    mapping(address => bool) public selectorRestricted;
    mapping(address => mapping(bytes4 => bool)) public allowedSelector;

    // The only storage `willPay` writes: one slot pair per sender.
    mapping(address => uint256) public senderSpentWei;
    mapping(address => uint256) public senderTxCount;

    // ------------------------------------------------------------------ setup

    /// @notice The module ships closed: no target is allowlisted and every cap and budget is
    ///         zero, so `willPay` refuses everything until the owner configures a policy.
    constructor(address registry_) {
        if (registry_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        registry = ISponsorRegistry(registry_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    receive() external payable {}

    // ------------------------------------------------------------------ ISponsor

    /// @inheritdoc ISponsor
    /// @dev Called by the node with the transaction sender as `msg.sender`. Returns the
    ///      canonical `true` only for requests the policy accepts; returns `false` for
    ///      every refusal (never reverts), per the Atlantic v0.19.0 sponsor rules.
    function willPay(PaymentContext calldata ctx) external override returns (bool willing) {
        (DenyReason reason, uint256 reservedWei) = _evaluate(ctx);
        if (reason != DenyReason.None) return false;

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
        uint256 spent = senderSpentWei[ctx.sender];
        // Overflow-safe form of `spent + reservedWei > senderBudgetWei`: a decline
        // must return false, never revert on arithmetic.
        if (spent > senderBudgetWei || reservedWei > senderBudgetWei - spent) {
            return (DenyReason.SenderBudgetExceeded, 0);
        }
        return (DenyReason.None, reservedWei);
    }

    function _selectorOf(bytes calldata data) internal pure returns (bytes4) {
        if (data.length < 4) return bytes4(0);
        return bytes4(data[:4]);
    }

    /// @dev Writes only the sender's own two mapping slots — no shared/global slot,
    ///      so approvals for different senders never serialise each other.
    function _charge(address sender, uint256 reservedWei) internal {
        senderSpentWei[sender] += reservedWei;
        senderTxCount[sender] += 1;
    }

    // ------------------------------------------------------------------ owner: policy

    /// @notice Set every numeric policy knob in one call — the "configure once" step that,
    ///         together with the target allowlist, turns a fresh deployment into a working
    ///         sponsor. The sender budget is a lifetime worst-case reservation budget (wei)
    ///         per sender; raising it is how an exhausted sender is topped up.
    function configure(uint64 maxGasPerTx_, uint256 maxFeePerGasCap_, uint256 senderBudgetWei_) external onlyOwner {
        maxGasPerTx = maxGasPerTx_;
        maxFeePerGasCap = maxFeePerGasCap_;
        senderBudgetWei = senderBudgetWei_;
        emit PolicyConfigured(maxGasPerTx_, maxFeePerGasCap_, senderBudgetWei_);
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

    /// @notice Lock PROS into this contract's SponsorRegistry vault. The registry probes this
    ///         contract with ERC-165 before accepting the deposit. Note the protocol funding
    ///         rule: the node only admits sponsored transactions whose payer vault holds at
    ///         least the water level `1000 * 20,000,000 * maxGasPrice` (20 PROS at the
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

    /// @notice Move PROS held by this contract (e.g. a claimed vault withdrawal) to the owner.
    function withdrawFunds(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = address(this).balance;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "transfer failed");
        emit FundsWithdrawn(to, amount);
    }
}
