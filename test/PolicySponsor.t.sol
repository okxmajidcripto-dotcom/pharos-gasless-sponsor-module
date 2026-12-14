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
        sponsor.configure({maxGasPerTx_: GAS, maxFeePerGasCap_: FEE, senderBudgetWei_: COST * 10});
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

    // ------------------------------------------------------------ happy path

    function testApproveHappyPath() public {
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.expectEmit(true, true, false, true, address(sponsor));
        emit PolicySponsor.SponsorshipApproved(sender, address(target), PingTarget.ping.selector, GAS, FEE, COST);
        vm.prank(sender);
        assertTrue(sponsor.willPay(ctx));
        assertEq(sponsor.senderSpentWei(sender), COST);
        assertEq(sponsor.senderTxCount(sender), 1);
    }

    function testShipsClosedByDefault() public {
        PolicySponsor fresh = new PolicySponsor(address(registry));
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.prank(sender);
        assertFalse(fresh.willPay(ctx));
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
        assertFalse(sponsor.willPay(ctx));
    }

    function testDenyOverGasCap() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 0, GAS + 1, FEE);
        vm.prank(sender);
        assertFalse(sponsor.willPay(ctx));
    }

    function testDenyOverFeeCap() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 0, GAS, FEE + 1);
        vm.prank(sender);
        assertFalse(sponsor.willPay(ctx));
    }

    function testDenySelectorWhenRestricted() public {
        sponsor.setSelectorRestricted(address(target), true);
        sponsor.setSelectorAllowed(address(target), PingTarget.ping.selector, true);

        // pong is not on the selector allowlist
        PaymentContext memory pongCtx = _ctx(sender, address(target), abi.encodeCall(PingTarget.pong, (1)));
        vm.prank(sender);
        assertFalse(sponsor.willPay(pongCtx));

        // ping still passes
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
    }

    function testDenyPausedThenUnpauseRestores() public {
        sponsor.setPaused(true);
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));

        sponsor.setPaused(false);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
    }

    function testDenyValueNotAllowed() public {
        PaymentContext memory ctx = _ctxFull(sender, address(target), _pingData(1), 1, GAS, FEE);
        vm.prank(sender);
        assertFalse(sponsor.willPay(ctx));

        sponsor.setAllowValue(true);
        vm.prank(sender);
        assertTrue(sponsor.willPay(ctx));
    }

    function testDenySenderMismatch() public {
        PaymentContext memory ctx = _ctx(sender, address(target), _pingData(1));
        vm.prank(stranger); // caller is not the context sender
        assertFalse(sponsor.willPay(ctx));
        assertEq(sponsor.senderSpentWei(sender), 0);
    }

    function testDenySenderBudgetExceeded() public {
        sponsor.configure(GAS, FEE, COST); // budget for exactly one request
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctx(sender, address(target), _pingData(2))));
    }

    function testBudgetIsPerSender() public {
        sponsor.configure(GAS, FEE, COST);
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        // sender's budget is exhausted but the stranger's is untouched
        vm.prank(stranger);
        assertTrue(sponsor.willPay(_ctx(stranger, address(target), _pingData(1))));
        assertEq(sponsor.senderSpentWei(stranger), COST);
    }

    // ------------------------------------------------------------ Atlantic v0.19.0 rules

    /// Decline is a clean `false`, never a revert, for every deny branch.
    function testDeclineReturnsFalseNeverReverts() public {
        // target not allowlisted
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctx(sender, address(otherTarget), _pingData(1))));
        // gas cap / fee cap / value / sender mismatch
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctxFull(sender, address(target), _pingData(1), 0, GAS + 1, FEE)));
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctxFull(sender, address(target), _pingData(1), 0, GAS, FEE + 1)));
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctxFull(sender, address(target), _pingData(1), 1, GAS, FEE)));
        vm.prank(stranger);
        assertFalse(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        // paused
        sponsor.setPaused(true);
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        sponsor.setPaused(false);
        // nothing was charged by any decline
        assertEq(sponsor.senderSpentWei(sender), 0);
        assertEq(sponsor.senderTxCount(sender), 0);
    }

    /// No clock in the decision: warping time (and rolling blocks) changes nothing,
    /// and the per-sender budget does not reset with time.
    function testDecisionIndependentOfTimestampAndBlock() public {
        sponsor.configure(GAS, FEE, COST); // exactly one request of budget
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));

        vm.warp(block.timestamp + 365 days);
        vm.roll(block.number + 1_000_000);
        // budget is lifetime: still exhausted a year later, clean false
        vm.prank(sender);
        assertFalse(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        assertEq(sponsor.senderSpentWei(sender), COST);

        // a fresh sender is still approved at the warped time: same decision inputs,
        // same outcome, regardless of timestamp/block.
        vm.prank(stranger);
        assertTrue(sponsor.willPay(_ctx(stranger, address(target), _pingData(1))));
        assertEq(sponsor.senderSpentWei(stranger), COST);
    }

    /// Approval writes only the sender's own two mapping slots — no shared/global
    /// slot that would serialise every sponsored transaction through this payer.
    function testApprovalWritesOnlyPerSenderSlots() public {
        vm.record();
        vm.prank(sender);
        assertTrue(sponsor.willPay(_ctx(sender, address(target), _pingData(1))));
        (, bytes32[] memory writes) = vm.accesses(address(sponsor));

        // storage layout (forge inspect): senderSpentWei slot 6, senderTxCount slot 7
        bytes32 spentSlot = keccak256(abi.encode(sender, uint256(6)));
        bytes32 countSlot = keccak256(abi.encode(sender, uint256(7)));
        assertEq(writes.length, 2);
        bool sawSpent;
        bool sawCount;
        for (uint256 i = 0; i < writes.length; i++) {
            if (writes[i] == spentSlot) sawSpent = true;
            if (writes[i] == countSlot) sawCount = true;
        }
        assertTrue(sawSpent);
        assertTrue(sawCount);

        // a second sender writes *different* slots: no cross-sender conflict
        vm.record();
        vm.prank(stranger);
        assertTrue(sponsor.willPay(_ctx(stranger, address(target), _pingData(1))));
        (, bytes32[] memory writes2) = vm.accesses(address(sponsor));
        assertEq(writes2.length, 2);
        for (uint256 i = 0; i < writes2.length; i++) {
            assertTrue(writes2[i] != spentSlot && writes2[i] != countSlot);
        }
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
        sponsor.configure(1, 1, 1);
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
