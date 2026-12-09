// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Test double for the Atlantic SponsorRegistry: same payer-facing surface and the
///         same deposit rules that matter to a contract payer — ERC-165 probes before a
///         deposit from an account with code is accepted, full-balance withdrawals only, and
///         claims that unlock 256 blocks after the withdrawal request.
contract MockSponsorRegistry {
    mapping(address => uint256) public lockedBalanceOf;
    mapping(address => uint256) public maxGasPriceOf;
    mapping(address => uint256) private _withdrawalAmount;
    mapping(address => uint256) private _withdrawalBlock;

    function withdrawalOf(address payer) external view returns (uint256 amount, uint256 readyBlock) {
        return (_withdrawalAmount[payer], _withdrawalBlock[payer]);
    }

    function lock() external payable {
        _lock(msg.sender, msg.value);
    }

    function lockFor(address payer) external payable {
        _lock(payer, msg.value);
    }

    function _lock(address payer, uint256 amount) internal {
        if (payer.code.length > 0) {
            require(_probe(payer, 0x01ffc9a7), "probe erc165");
            require(!_probe(payer, 0xffffffff), "probe invalid id");
            require(_probe(payer, 0x1e0cf379), "probe isponsor");
        }
        lockedBalanceOf[payer] += amount;
    }

    function _probe(address payer, bytes4 interfaceId) internal view returns (bool) {
        (bool ok, bytes memory ret) =
            payer.staticcall{gas: 30_000}(abi.encodeWithSignature("supportsInterface(bytes4)", interfaceId));
        require(ok && ret.length == 32, "probe failed");
        return abi.decode(ret, (bool));
    }

    function setMaxGasPrice(uint256 maxGasPrice) external {
        maxGasPriceOf[msg.sender] = maxGasPrice;
    }

    function withdraw(uint256 amount) external {
        require(amount == lockedBalanceOf[msg.sender], "full balance only");
        lockedBalanceOf[msg.sender] = 0;
        _withdrawalAmount[msg.sender] = amount;
        _withdrawalBlock[msg.sender] = block.number + 256;
    }

    function claim() external {
        uint256 amount = _withdrawalAmount[msg.sender];
        require(amount > 0, "nothing to claim");
        require(block.number >= _withdrawalBlock[msg.sender], "not ready");
        _withdrawalAmount[msg.sender] = 0;
        _withdrawalBlock[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "claim transfer failed");
    }

    receive() external payable {}
}
