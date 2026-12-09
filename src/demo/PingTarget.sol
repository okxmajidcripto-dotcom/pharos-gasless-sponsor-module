// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal demo target for the PolicySponsor module: a counter any account can ping.
/// @dev `ping(0)` reverts on purpose — it is the application-level failure used to prove
///      boundary C (a sponsored transaction whose body reverts still charges the payer).
///      `pong` exists so selector allowlists have a second function to allow or refuse.
contract PingTarget {
    event Ping(address indexed sender, uint256 value, uint256 count);
    event Pong(address indexed sender, uint256 value, uint256 count);

    error ZeroValue();

    mapping(address => uint256) public pingCount;
    uint256 public totalPings;
    uint256 public lastValue;

    function ping(uint256 value) external returns (uint256 count) {
        if (value == 0) revert ZeroValue();
        count = ++pingCount[msg.sender];
        totalPings += 1;
        lastValue = value;
        emit Ping(msg.sender, value, count);
    }

    function pong(uint256 value) external returns (uint256 count) {
        if (value == 0) revert ZeroValue();
        count = ++pingCount[msg.sender];
        totalPings += 1;
        lastValue = value;
        emit Pong(msg.sender, value, count);
    }
}
