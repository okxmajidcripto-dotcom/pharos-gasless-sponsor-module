// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice One call of a sponsored transaction, as the node derives it from the 0x53 envelope.
struct Call {
    address to;
    uint256 value;
    bytes data;
}

/// @notice The 8-field context the node passes to `willPay` (Pharos sponsored-transaction proposal).
/// @dev Field order: chainId, sender, nonce, gasLimit, maxFeePerGas, maxPriorityFeePerGas, calls,
///      payerData. Field 4 is the gas limit, field 5 the max fee per gas, field 6 the max
///      priority fee per gas.
struct PaymentContext {
    uint256 chainId;
    address sender;
    uint64 nonce;
    uint64 gasLimit;
    uint256 maxFeePerGas;
    uint256 maxPriorityFeePerGas;
    Call[] calls;
    bytes payerData;
}

/// @notice Contract payer interface for Pharos native sponsored transactions (EIP-2718 type 0x53).
/// @dev The node calls `willPay` with the transaction sender as caller before the body runs.
///      Only the canonical ABI encoding of `true` authorizes payment. The interface id used by
///      ERC-165 probes is the `willPay` selector itself: 0x1e0cf379.
interface ISponsor {
    function willPay(PaymentContext calldata ctx) external returns (bool willing);
}
