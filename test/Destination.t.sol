// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {IDestinationSettler} from "../src/lib/Interfaces.sol";

contract DestinationTest is Harness {
    bytes32 internal id;
    uint32 internal deadline;

    function setUp() public override {
        super.setUp();
        Order memory o;
        (o, id) = _openAndRegister(1, 600);
        deadline = o.fillDeadline;
    }

    function _state() internal view returns (uint256 reserved, uint256 filled, uint256 count, bool closed) {
        (,,,, reserved, filled, count,,, closed) = dest.orders(id);
    }

    // ---------------------------------------------------------------- register

    function test_register_landed_via_callback() public view {
        (,,,,,,,, bool registered,) = dest.orders(id);
        assertTrue(registered);
    }

    function test_register_is_idempotent_and_guarded() public noSilentFailures {
        vm.prank(UNI_PROXY);
        dest.register(address(reactive), id, address(1), address(2), 3, 4); // ignored, already registered
        (address r,, uint256 outAmt,,,,,,,) = dest.orders(id);
        assertEq(r, recipient);
        assertEq(outAmt, OUT_AMT);

        vm.expectRevert(_notProxy(address(this), UNI_PROXY));
        dest.register(address(reactive), id, address(1), address(2), 3, 4); // not the proxy
        vm.prank(UNI_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.register(address(0xBEEF), id, address(1), address(2), 3, 4); // wrong sender
    }

    // ----------------------------------------------------------------- reserve

    function test_reserve_pulls_bond_and_caps_total() public noSilentFailures {
        uint256 before_ = uniToken.balanceOf(solverA);
        _reserve(solverA, id, 400e6);
        assertEq(before_ - uniToken.balanceOf(solverA), 40e6); // 10% bond
        _reserve(solverB, id, 600e6);
        vm.prank(solverC);
        vm.expectRevert(DestinationSettler.Overbooked.selector);
        dest.reserve(id, 1);
    }

    function test_reserve_expiry_capped_by_fillDeadline() public noSilentFailures {
        vm.warp(deadline - 10);
        _reserve(solverA, id, 100e6);
        (,,,, uint32 expiry,) = dest.reservations(id, solverA);
        assertEq(expiry, deadline);
    }

    function test_reserve_unregistered_reverts() public noSilentFailures {
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.NotRegistered.selector);
        dest.reserve(keccak256("x"), 1);
    }

    function test_reserve_twice_while_active_reverts() public noSilentFailures {
        _reserve(solverA, id, 100e6);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ReservationActive.selector);
        dest.reserve(id, 100e6);
    }

    function test_reserve_sweeps_expired_and_frees_capacity() public noSilentFailures {
        _reserve(solverA, id, 1000e6); // fully booked
        vm.warp(block.timestamp + 31); // A's window passes without a fill
        uint256 recipientBefore = uniToken.balanceOf(recipient);
        _reserve(solverB, id, 500e6); // sweep slashes A, frees capacity
        assertEq(uniToken.balanceOf(recipient) - recipientBefore, 100e6);
        (uint256 reserved,,,) = _state();
        assertEq(reserved, 500e6);
    }

    function test_at_most_eight_distinct_solvers() public noSilentFailures {
        for (uint256 i; i < 8; ++i) {
            address s = address(uint160(0x1000 + i));
            uniToken.mint(s, 1000e6);
            vm.startPrank(s);
            uniToken.approve(address(dest), type(uint256).max);
            dest.reserve(id, 10e6);
            vm.stopPrank();
        }
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.TooManySolvers.selector);
        dest.reserve(id, 10e6);
    }

    // -------------------------------------------------------------------- fill

    function test_fill_pays_recipient_and_returns_bond_pro_rata() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        uint256 a0 = uniToken.balanceOf(solverA);
        _fill(solverA, id, 100e6);
        assertEq(uniToken.balanceOf(recipient), 100e6);
        assertEq(uniToken.balanceOf(solverA), a0 - 100e6 + 10e6); // 25% of 40 bond back
        _fill(solverA, id, 300e6);
        assertEq(uniToken.balanceOf(solverA), a0 - 400e6 + 40e6); // whole bond back
        assertEq(uniToken.balanceOf(address(dest)), 0);
    }

    function test_fill_overfill_reverts() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.Overfill.selector);
        dest.fill(id, 400e6 + 1, solverA);
    }

    function test_fill_without_reservation_reverts() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        vm.prank(solverB);
        vm.expectRevert(DestinationSettler.NoReservation.selector);
        dest.fill(id, 1, solverB);
    }

    function test_fill_after_reservation_expiry_reverts() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        vm.warp(block.timestamp + 31);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ReservationExpired.selector);
        dest.fill(id, 1, solverA);
    }

    function test_fill_after_fillDeadline_reverts() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        vm.warp(deadline + 1);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.PastDeadline.selector);
        dest.fill(id, 1, solverA);
    }

    function test_fill_allowed_exactly_at_deadline() public noSilentFailures {
        vm.warp(deadline - 5);
        _reserve(solverA, id, 100e6);
        vm.warp(deadline);
        _fill(solverA, id, 100e6);
        (, uint256 filled,,) = _state();
        assertEq(filled, 100e6);
    }

    function test_rereserve_after_full_fill() public noSilentFailures {
        for (uint256 i; i < 3; ++i) {
            _reserve(solverA, id, 100e6);
            _fill(solverA, id, 100e6);
        }
        (uint256 reserved, uint256 filled, uint256 count,) = _state();
        assertEq(filled, 300e6);
        assertEq(reserved, 300e6);
        assertEq(count, 3);
        assertEq(dest.solversOf(id).length, 1);
    }

    // ------------------------------------------------------------------- close

    function test_close_early_is_noop_not_revert() public noSilentFailures {
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, deadline);
        (,,, bool closed) = _state();
        assertFalse(closed);
    }

    function test_close_slashes_unfilled_remainder_to_recipient() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 100e6); // 10 of 40 bond back; 30 left for 300 unfilled
        uint256 r0 = uniToken.balanceOf(recipient);
        vm.warp(deadline + 1);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, deadline);
        assertEq(uniToken.balanceOf(recipient) - r0, 30e6);
        assertEq(uniToken.balanceOf(address(dest)), 0);
        (uint256 reserved,,, bool closed) = _state();
        assertTrue(closed);
        assertEq(reserved, 100e6);
    }

    function test_close_twice_is_noop() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        vm.warp(deadline + 1);
        vm.startPrank(UNI_PROXY);
        dest.close(address(reactive), id, deadline);
        uint256 bal = uniToken.balanceOf(recipient);
        dest.close(address(reactive), id, deadline);
        vm.stopPrank();
        assertEq(uniToken.balanceOf(recipient), bal);
    }

    function test_close_unregistered_order_by_supplied_deadline() public noSilentFailures {
        bytes32 ghost = keccak256("ghost");
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), ghost, uint32(block.timestamp + 100)); // early: no-op
        vm.warp(block.timestamp + 101);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), ghost, uint32(block.timestamp - 1));
        (,,,,,,,,, bool closed) = dest.orders(ghost);
        assertTrue(closed);
        vm.prank(UNI_PROXY);
        dest.register(address(reactive), ghost, recipient, address(uniToken), OUT_AMT, uint32(block.timestamp + 100)); // late register: no-op
        (,,,,,,,, bool registered,) = dest.orders(ghost);
        assertFalse(registered);
    }

    function test_close_requires_proxy_and_sender() public noSilentFailures {
        vm.expectRevert(_notProxy(address(this), UNI_PROXY));
        dest.close(address(reactive), id, deadline);
        vm.prank(UNI_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.close(address(0xBEEF), id, deadline);
    }

    // ------------------------------------------------------------------ replay

    function _threeFills() internal {
        _reserve(solverA, id, 300e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
    }

    function test_replayFills_reemits_stored_fills_in_range() public noSilentFailures {
        _threeFills();
        vm.expectEmit(true, false, false, true, address(dest));
        emit IDestinationSettler.FillReplayed(id, 100e6, solverA, 2);
        vm.expectEmit(true, false, false, true, address(dest));
        emit IDestinationSettler.FillReplayed(id, 100e6, solverA, 3);
        vm.prank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 2, 25); // clamps to fillCount
    }

    function test_replayFills_out_of_range_never_reverts() public noSilentFailures {
        _threeFills();
        vm.recordLogs();
        vm.startPrank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 50, 25); // past the end
        dest.replayFills(address(reactive), id, 1, 0); // zero count
        dest.replayFills(address(reactive), keccak256("none"), 1, 25); // unknown order
        vm.stopPrank();
        assertEq(vm.getRecordedLogs().length, 0, "an out-of-range request replays nothing");
    }

    function test_replayFills_caps_batch_size() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        for (uint256 i; i < 30; ++i) _fill(solverA, id, 1e6);
        vm.recordLogs();
        vm.prank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 1, 1000);
        assertEq(vm.getRecordedLogs().length, dest.MAX_REPLAY());
    }

    function test_replayFills_requires_proxy_and_reactive_sender() public noSilentFailures {
        _threeFills();
        vm.expectRevert(_notProxy(address(this), UNI_PROXY));
        dest.replayFills(address(reactive), id, 1, 25);
        vm.prank(UNI_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.replayFills(address(0xBEEF), id, 1, 25);
    }

    function test_close_reannounces_OrderClosed_when_already_closed() public noSilentFailures {
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 100e6);
        vm.warp(deadline + 1);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, deadline);

        vm.expectEmit(true, false, false, true, address(dest));
        emit IDestinationSettler.OrderClosed(id, 100e6, 1, 30e6);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, deadline); // second close: no state change, event again
    }

    function test_fill_amount_above_uint96_is_rejected() public noSilentFailures {
        bytes32 big = keccak256("big");
        uint256 huge = uint256(type(uint96).max) + 1e6;
        vm.prank(UNI_PROXY);
        dest.register(address(reactive), big, recipient, address(uniToken), huge, uint32(block.timestamp + 600));
        uniToken.mint(solverA, huge);
        vm.startPrank(solverA);
        dest.reserve(big, huge);
        vm.expectRevert(DestinationSettler.AmountTooLarge.selector);
        dest.fill(big, huge, solverA);
        vm.stopPrank();
    }
}
