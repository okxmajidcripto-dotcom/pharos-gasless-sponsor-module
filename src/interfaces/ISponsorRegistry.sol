// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice The subset of the Pharos SponsorRegistry (Atlantic:
///         0x6971878D08a820dCd2ac83a879752788aDE4F6C5) that a contract payer uses.
/// @dev A payer's gas fees are settled from its locked balance in this registry. Before a
///      deposit (`lock` / `lockFor`) from a payer with code, the registry probes the payer with
///      ERC-165: supportsInterface(0x01ffc9a7) must be true, supportsInterface(0xffffffff) must
///      be false and supportsInterface(0x1e0cf379) must be true, or the deposit reverts.
///      `withdraw` must be called with the full locked balance; `claim` pays out once the block
///      recorded in `withdrawalOf` is reached.
interface ISponsorRegistry {
    function lock() external payable;
    function lockFor(address payer) external payable;
    function setMaxGasPrice(uint256 maxGasPrice) external;
    function withdraw(uint256 amount) external;
    function claim() external;
    function lockedBalanceOf(address payer) external view returns (uint256);
    function maxGasPriceOf(address payer) external view returns (uint256);
    function withdrawalOf(address payer) external view returns (uint256 amount, uint256 readyBlock);
}
