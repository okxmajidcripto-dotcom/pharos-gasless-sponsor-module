// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PolicySponsor} from "../src/PolicySponsor.sol";
import {PingTarget} from "../src/demo/PingTarget.sol";
import {PaymentContext, Call} from "../src/interfaces/ISponsor.sol";
import {MockSponsorRegistry} from "./mocks/MockSponsorRegistry.sol";

contract PolicySponsorTest is Test {
    uint256 internal constant FEE = 1 gwei;
    uint64 internal constant GAS = 200_000;
    uint256 internal constant COST = uint256(GAS) * FEE; // 0.0002 PHRS worst case per request

    PolicySponsor internal sponsor;
    PingTarget internal target;
    PingTarget internal otherTarget;
    MockSponsorRegistry internal registry;

    address internal sender = address(0xA11CE);
    address internal stranger = address(0xB0B);

    receive() external payable {}

    function setUp() public {
        registry = new MockSponsorRegistry();
        sponsor = new PolicySponsor(address(registry));
        target = new PingTarget();
        otherTarget = new PingTarget();
        _configureDefault();
        sponsor.setTargetAllowed(address(target), true);
    }

    function _configureDefault() internal {
        sponsor.configure({
            maxGasPerTx_: GAS,
            maxFeePerGasCap_: FEE,
            senderBudgetWei_: COST * 10,
            globalBudgetWei_: COST * 100,
            periodSeconds_: 1 days
        });
    }

    function _ctx(address from, address to, bytes memory data) internal view returns (PaymentContext memory ctx) {
        return _ctxFull(from, to, data, 0, GAS, FEE);
    }

    function _ctxFull(
        address from,
        address to,
        bytes memory data,
        uint256 value,
        uint64 gasLimit,
        uint256 maxFee
    ) internal view returns (PaymentContext memory ctx) {
        Call[] memory calls = new Call[](1);
        calls[0] = Call({to: to, value: value, data: data});
        ctx = PaymentContext({
            chainId: block.chainid,
            sender: from,
            nonce: 0,
            gasLimit: gasLimit,
            maxFeePerGas: maxFee,
            maxPriorityFeePerGas: 0,
            calls: calls,
            payerData: ""
        });
    }

    function _pingData(uint256 v) internal pure returns (bytes memory) {
        return abi.encodeCall(PingTarget.ping, (v));
    }

    function _denied(PolicySponsor.DenyReason reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(PolicySponsor.Denied.selector, reason);
    }

    // ------------------------------------------------------------ happy path

    function testApproveHappyPath() public {
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.expectEmit(true, true, false, true, address(sponsor));
        emit PolicySponsor.SponsorshipApproved(sender, address(target), PingTarget.ping.selector, GAS, FEE, COST);
        vm.prank(sender);
        assertTrue(sponsor.willPay(ctx));
        assertEq(sponsor.senderSpentWei(sender), COST);
        assertEq(sponsor.senderTxCount(sender), 1);
        assertEq(sponsor.globalSpentWei(), COST);
    }

    function testShipsClosedByDefault() public {
        PolicySponsor fresh = new PolicySponsor(address(registry));
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.TargetNotAllowed));
        fresh.willPay(ctx);
    }

    function testCheckPolicyView() public {
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.prank(sender);
        (bool ok, PolicySponsor.DenyReason reason, uint256 reserved) = sponsor.checkPolicy(ctx);
        assertTrue(ok);
        assertEq(uint256(reason), uint256(PolicySponsor.DenyReason.None));
        assertEq(reserved, COST);
        // the view must not consume budget
        assertEq(sponsor.senderSpentWei(sender), 0);
    }

    // ------------------------------------------------------------ refusals

    function testDenyNonAllowlistedTarget() public {
        PaymentContext memory ctx = _ctx(sender, address(otherTarget), _pingData(1));
        vm.prank(sender);
        (bool ok, PolicySponsor.DenyReason reason,) = sponsor.checkPolicy(ctx);
        assertFalse(ok);
        assertEq(uint256(reason), uint256(PolicySponsor.DenyReason.TargetNotAllowed));
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.TargetNotAllowed));
        sponsor.willPay(ctx);
    }

    function testDenyOverGasCap() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 0, GAS + 1, FEE);
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.GasCapExceeded));
        sponsor.willPay(ctx);
    }

    function testDenyOverFeeCap() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 0, GAS, FEE + 1);
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.FeeCapExceeded));
        sponsor.willPay(ctx);
    }

    function testDenySelectorWhenRestricted() public {
        sponsor.setSelectorRestricted(address(target), true);
        sponsor.setSelectorAllowed(address(target), PingTarget.ping.selector, true);

        // pong is not on the selector allowlist
        PaymentContext memory pongCtx = _ctx(sender, address(target), abi.encodeCall(PingTarget.pong, (1)));
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.SelectorNotAllowed));
        sponsor.willPay(pongCtx);

        // ping still passes
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
    }

    function testDenyPausedThenUnpauseRestores() public {
        sponsor.setPaused(true);
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.Paused));
        sponsor.willPay(_ctx(sender, address(target), _pingData(1)));

        sponsor.setPaused(false);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
    }

    function testDenyValueNotAllowed() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 1, GAS, FEE);
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.ValueNotAllowed));
        sponsor.willPay(ctx);

        sponsor.setAllowValue(true);
        vm.prank(sender);
        assertTrue(sponsor.willPay(ctx));
    }

    function testDenySenderMismatch() public {
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.prank(stranger); // caller is not the context sender
        vm.expectRevert(_denied(PolicySponsor.DenyReason.SenderMismatch));
        sponsor.willPay(ctx);
        assertEq(sponsor.senderSpentWei(sender), 0);
    }

    function testDenySenderBudgetExceeded() public {
        sponsor.configure(GAS, FEE, COST, COST * 100, 1 days); // budget for exactly one request
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        vm.prank(sender);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.SenderBudgetExceeded));
        sponsor.willPay(_ctx(sender, address(target), _pingData(2)));
    }

    function testDenyGlobalBudgetExceeded() public {
        sponsor.configure(GAS, FEE, COST * 10, COST, 1 days); // global budget for one request total
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        vm.prank(stranger);
        vm.expectRevert(_denied(PolicySponsor.DenyReason.GlobalBudgetExceeded));
        sponsor.willPay(_ctx(stranger, address(target), _pingData(1)));
    }

    function testBudgetIsPerSender() public {
        sponsor.configure(GAS, FEE, COST, COST * 100, 1 days);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        // sender's budget is exhausted but the stranger's is untouched
        vm.prank(stranger);
        assertTrue(sponsor.willPay(_ctx(stranger, address(target), _pingData(1))));
        assertEq(sponsor.senderSpentWei(stranger), COST);
    }

    function testPeriodResetRestoresBudget() public {
        sponsor.configure(GAS, FEE, COST, COST * 100, 1 days);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        assertEq(sponsor.senderSpentWei(sender), COST); // reset, then charged once
        assertEq(sponsor.senderTxCount(sender), 2); // lifetime count is not reset
    }

    // ------------------------------------------------------------ boundary C at contract level

    function testRevertingBodyStillConsumesBudget() public {
        // the node accepts the request (ping(0) is a well-formed call to an allowlisted
        // target), then the body reverts: the reservation must stay charged.
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(0));
        vm.prank(sender);
        assertTrue(sponsor.willPay(ctx));
        assertEq(sponsor.senderSpentWei(sender), COST);

        vm.expectRevert(PingTarget.ZeroValue.selector);
        target.ping(0);
        assertEq(sponsor.senderSpentWei(sender), COST);
        assertEq(target.totalPings(), 0);
    }

    // ------------------------------------------------------------ ERC-165 + vault

    function testSupportsInterfaceProbes() public view {
        assertTrue(sponsor.supportsInterface(0x01ffc9a7));
        assertFalse(sponsor.supportsInterface(0xffffffff));
        assertTrue(sponsor.supportsInterface(0x1e0cf379));
        assertFalse(sponsor.supportsInterface(0xdeadbeef));
    }

    function testVaultLifecycleAgainstMockRegistry() public {
        vm.deal(address(this), 10 ether);
        sponsor.fundVault{value: 1 ether}();
        assertEq(registry.lockedBalanceOf(address(sponsor)), 1 ether);

        sponsor.setVaultMaxGasPrice(FEE);
        assertEq(registry.maxGasPriceOf(address(sponsor)), FEE);

        sponsor.requestVaultWithdrawal();
        (uint256 amount, uint256 readyBlock) = registry.withdrawalOf(address(sponsor));
        assertEq(amount, 1 ether);
        assertEq(readyBlock, block.number + 256);

        vm.roll(block.number + 256);
        sponsor.claimVaultWithdrawal();
        assertEq(address(sponsor).balance, 1 ether);

        uint256 before = address(this).balance;
        sponsor.withdrawFunds(address(this));
        assertEq(address(this).balance, before + 1 ether);
    }

    // ------------------------------------------------------------ access control

    function testOnlyOwnerGuards() public {
        vm.prank(stranger);
        vm.expectRevert(PolicySponsor.NotOwner.selector);
        sponsor.setPaused(true);
        vm.prank(stranger);
        vm.expectRevert(PolicySponsor.NotOwner.selector);
        sponsor.configure(1, 1, 1, 1, 1);
        vm.prank(stranger);
        vm.expectRevert(PolicySponsor.NotOwner.selector);
        sponsor.setTargetAllowed(address(target), true);
    }

    function testPingTargetBasics() public {
        vm.prank(sender);
        assertEq(target.ping(3), 1);
        assertEq(target.pingCount(sender), 1);
        assertEq(target.totalPings(), 1);
        vm.expectRevert(PingTarget.ZeroValue.selector);
        target.ping(0);
    }
}
