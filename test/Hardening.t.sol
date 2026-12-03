// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {FillBondReactive} from "../src/FillBondReactive.sol";
import {IOriginSettler, IDestinationSettler} from "../src/lib/Interfaces.sol";

/// @notice Regression tests for the bugs found in the final audit. Each of these failed before the fix.
contract HardeningTest is Harness {
    bytes32 internal id;
    Order internal ord;

    event CallbackAbandoned(bytes32 indexed key);
    event ReplayAbandoned(bytes32 indexed orderId);
    event CloseAbandoned(bytes32 indexed orderId);

    function setUp() public override {
        super.setUp();
        (ord, id) = _openAndRegister(1, 600);
    }

    function _drain() internal {
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done) deliverCallback(j);
        }
    }

    // ============================================================ B1: zero repay address

    /// A zero repay address makes Base's release revert forever, and Lasna would retry it forever.
    function test_B1_fill_rejects_zero_repay_address() public noSilentFailures {
        _reserve(solverA, id, 100e6);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ZeroRepay.selector);
        dest.fill(id, 1e6, address(0));
    }

    // ============================================================ B3: free sybil slot exhaustion

    function test_B3_reservation_below_one_percent_reverts() public noSilentFailures {
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ReservationTooSmall.selector);
        dest.reserve(id, 10e6 - 1); // 1% of 1000e6 is 10e6
        _reserve(solverA, id, 10e6); // exactly the minimum is fine
    }

    function test_B3_the_final_remainder_below_the_minimum_is_still_reservable() public noSilentFailures {
        _reserve(solverA, id, 996e6);
        _reserve(solverB, id, 4e6); // capacity left is 4e6, below the 10e6 minimum, but it is exactly the remainder
        vm.prank(solverC);
        vm.expectRevert(DestinationSettler.Overbooked.selector);
        dest.reserve(id, 1);
    }

    function test_B3_zero_bond_reservation_is_rejected() public noSilentFailures {
        bytes32 tiny = keccak256("tiny-order");
        vm.prank(UNI_PROXY);
        dest.register(address(reactive), tiny, recipient, address(uniToken), 100, uint32(block.timestamp + 600));
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ZeroBond.selector);
        dest.reserve(tiny, 9); // minimum is 1 unit, but a 10% bond of 9 units rounds to 0
    }

    function test_B3_expired_reservations_free_their_slots() public noSilentFailures {
        for (uint256 i; i < 8; ++i) {
            address s = address(uint160(0x2000 + i));
            uniToken.mint(s, 100e6);
            vm.startPrank(s);
            uniToken.approve(address(dest), type(uint256).max);
            dest.reserve(id, 10e6);
            vm.stopPrank();
        }
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.TooManySolvers.selector);
        dest.reserve(id, 10e6); // all 8 slots held

        vm.warp(block.timestamp + 31); // they all expire without filling
        _reserve(solverA, id, 10e6); // a ninth solver gets in: the sweep freed the slots
        assertEq(dest.solversOf(id).length, 1);
    }

    function test_B3_a_sybil_pays_a_real_bond_every_cycle() public noSilentFailures {
        uint256 recipientBefore = uniToken.balanceOf(recipient);
        for (uint256 cycle; cycle < 3; ++cycle) {
            for (uint256 i; i < 8; ++i) {
                address s = address(uint160(0x3000 + i));
                if (uniToken.allowance(s, address(dest)) == 0) {
                    uniToken.mint(s, 100e6);
                    vm.prank(s);
                    uniToken.approve(address(dest), type(uint256).max);
                }
                vm.prank(s);
                dest.reserve(id, 10e6);
            }
            vm.warp(block.timestamp + 31);
            dest.sweep(id);
        }
        // 3 cycles x 8 sybils x a 1e6 bond each, all slashed to the order recipient
        assertEq(uniToken.balanceOf(recipient) - recipientBefore, 3 * 8 * 1e6);
    }

    function test_B3_a_fully_filled_solver_can_reserve_again_and_slots_are_not_leaked() public noSilentFailures {
        for (uint256 i; i < 20; ++i) {
            _reserve(solverA, id, 10e6);
            _fill(solverA, id, 10e6);
        }
        assertEq(dest.solversOf(id).length, 1);
    }

    // ============================================================ B2: bounded retries

    /// @dev An order with a far-away deadline, so tests that warp hours forward only exercise the retry logic.
    function _longOrderWithOneFill() internal returns (bytes32 oid, bytes32 fillKey) {
        (, oid) = _openAndRegister(77, 400_000);
        _reserve(solverA, oid, 100e6);
        _fill(solverA, oid, 10e6);
        fillKey = keccak256(abi.encode(oid, uint256(1)));
    }

    function _pendingState(bytes32 key) internal view returns (bool active, bool abandoned, uint8 attempts) {
        (,,, attempts,, active, abandoned,) = reactive.pending(key);
    }

    function test_B2_an_unacknowledged_callback_is_abandoned_after_the_cap_and_can_be_rearmed() public noSilentFailures {
        (, bytes32 key) = _longOrderWithOneFill();
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1); // Lasna requests release
        bytes4 sel = IOriginSettler.release.selector;
        dropCallbacks(sel);
        assertEq(reactive.unackedCount(), 1);

        uint256 cap = reactive.MAX_ACK_ATTEMPTS();
        for (uint256 i; i < cap; ++i) {
            cronOnly(1000); // beyond the maximum backoff, so every tick retries
            dropCallbacks(sel);
        }
        (bool active, bool abandoned, uint8 attempts) = _pendingState(key);
        assertTrue(active);
        assertFalse(abandoned, "still retrying at the cap");
        assertEq(attempts, cap);

        vm.expectEmit(true, false, false, false, address(reactive));
        emit CallbackAbandoned(key);
        cronOnly(1000); // the next tick gives up instead of retrying
        (active, abandoned,) = _pendingState(key);
        assertTrue(active && abandoned, "abandoned, but remembered");
        assertEq(reactive.unackedCount(), 0, "no longer keeps cron alive");

        uint256 sent = _countCallbacks(sel);
        cronOnly(1000);
        assertEq(_countCallbacks(sel), sent, "no more retries once abandoned");

        // an operator fixes the cause and re-arms it; the retry then lands
        vm.expectRevert(FillBondReactive.NotOwner.selector);
        vm.prank(makeAddr("stranger"));
        reactive.rearm(key);
        reactive.rearm(key);
        assertEq(reactive.unackedCount(), 1);
        cronOnly(1000);
        _drain();
        settle();
        assertEq(baseToken.balanceOf(solverA), 10e6 * IN_AMT / OUT_AMT);
        (active,,) = _pendingState(key);
        assertFalse(active, "acknowledged and cleared");
        assertEq(reactive.unackedCount(), 0);
    }

    function test_B2_a_late_receipt_still_clears_an_abandoned_entry() public noSilentFailures {
        (bytes32 oid, bytes32 key) = _longOrderWithOneFill();
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1);
        bytes4 sel = IOriginSettler.release.selector;
        dropCallbacks(sel);
        for (uint256 i; i < reactive.MAX_ACK_ATTEMPTS() + 1; ++i) {
            cronOnly(1000);
            dropCallbacks(sel);
        }
        (, bool abandoned,) = _pendingState(key);
        assertTrue(abandoned);

        // the original callback finally executes on Base
        vm.prank(BASE_PROXY);
        origin.release(address(reactive), oid, key, solverA, 10e6 * IN_AMT / OUT_AMT);
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1); // the Released receipt reaches Lasna
        (bool active,,) = _pendingState(key);
        assertFalse(active);
        assertEq(reactive.unackedCount(), 0);
    }

    function test_B2_replay_requests_are_capped_then_rearmed() public noSilentFailures {
        _reserve(solverA, id, 300e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _collectLogs();
        _pullCallbacks();
        uint256 n;
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i] && inbox[i].topic0 == T_FILLED && ++n == 2) inboxDone[i] = true; // seq 2 lost
        }
        settle();
        vm.warp(ord.fillDeadline + 6);
        tick(0); // closed, stuck
        assertEq(reactive.stuckOrders(), 1);

        bytes4 sel = IDestinationSettler.replayFills.selector;
        for (uint256 i; i < reactive.MAX_REPLAY_ATTEMPTS(); ++i) {
            assertTrue(cronOnly(3000));
            dropCallbacks(sel);
        }
        assertEq(_countCallbacks(sel), reactive.MAX_REPLAY_ATTEMPTS());
        assertEq(reactive.stuckOrders(), 1);

        vm.expectEmit(true, false, false, false, address(reactive));
        emit ReplayAbandoned(id);
        cronOnly(3000);
        assertEq(reactive.stuckOrders(), 0, "gave up");
        assertTrue(reactive.replayAbandoned(id));
        assertEq(_cronTopic(), 0, "and stopped billing cron");
        assertEq(_countCallbacks(sel), reactive.MAX_REPLAY_ATTEMPTS(), "no further requests");

        vm.expectRevert(FillBondReactive.NotOwner.selector);
        vm.prank(makeAddr("stranger"));
        reactive.rearmOrder(id);
        reactive.rearmOrder(id);
        assertEq(reactive.stuckOrders(), 1);
        assertFalse(reactive.replayAbandoned(id));

        tick(1); // the re-armed request now lands and heals the order
        settle();
        assertTrue(origin.closedOut(id));
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT);
        assertEq(reactive.stuckOrders(), 0);
    }

    function test_B2_close_requests_are_capped_then_rearmed() public noSilentFailures {
        vm.warp(ord.fillDeadline + 6);
        bytes4 sel = IDestinationSettler.close.selector;
        for (uint256 i; i < reactive.MAX_CLOSE_ATTEMPTS(); ++i) {
            assertTrue(cronOnly(2000)); // beyond the maximum close backoff
            dropCallbacks(sel);
        }
        assertEq(_countCallbacks(sel), reactive.MAX_CLOSE_ATTEMPTS());
        assertEq(reactive.awaitingClose(), 1);

        vm.expectEmit(true, false, false, false, address(reactive));
        emit CloseAbandoned(id);
        cronOnly(2000);
        assertEq(reactive.awaitingClose(), 0, "gave up on an order that never closes");
        assertTrue(reactive.closeAbandoned(id));
        assertEq(_cronTopic(), 0);
        assertEq(_countCallbacks(sel), reactive.MAX_CLOSE_ATTEMPTS());

        reactive.rearmOrder(id);
        assertEq(reactive.awaitingClose(), 1);
        tick(1);
        assertTrue(origin.closedOut(id));
        assertEq(origin.refunded(id), IN_AMT);
        assertEq(reactive.awaitingClose(), 0);
    }

    function test_B2_a_late_OrderClosed_after_abandonment_does_not_underflow_the_counters() public noSilentFailures {
        vm.warp(ord.fillDeadline + 6);
        bytes4 sel = IDestinationSettler.close.selector;
        for (uint256 i; i < reactive.MAX_CLOSE_ATTEMPTS() + 1; ++i) {
            cronOnly(2000);
            dropCallbacks(sel);
        }
        assertTrue(reactive.closeAbandoned(id));
        assertEq(reactive.awaitingClose(), 0);

        // Unichain closes the order after all (somebody funded it); its OrderClosed reaches Lasna
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, ord.fillDeadline);
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1);
        assertEq(reactive.awaitingClose(), 0, "no double decrement");
        assertFalse(reactive.closeAbandoned(id));
        settle();
        assertTrue(origin.closedOut(id));
    }

    function test_B2_rearm_of_a_non_abandoned_item_is_rejected() public noSilentFailures {
        vm.expectRevert(FillBondReactive.NotAbandoned.selector);
        reactive.rearm(keccak256("nothing"));
        vm.expectRevert(FillBondReactive.NotAbandoned.selector);
        reactive.rearmOrder(id);
    }

    // ----------------------------------------------------------------- gaps found by the mutation check

    /// An order Lasna gave up on must not keep the (expensive) fast tick running for the other orders.
    function test_B2_an_abandoned_order_does_not_force_the_fast_tick_for_others() public noSilentFailures {
        _openAndRegister(2, 400_000); // far-away deadline, still waiting
        vm.warp(ord.fillDeadline + 6); // order 1 is overdue
        bytes4 sel = IDestinationSettler.close.selector;
        for (uint256 i; i < reactive.MAX_CLOSE_ATTEMPTS(); ++i) {
            cronOnly(2000);
            dropCallbacks(sel);
        }
        cronOnly(2000);
        assertTrue(reactive.closeAbandoned(id), "order 1 abandoned");
        assertEq(reactive.awaitingClose(), 1, "order 2 is still waiting");
        assertEq(_cronTopic(), Constants.CRON100_TOPIC, "only a far-away order waits: coarse tick, not fast");
    }

    /// Once Lasna gave up replaying an order, a re-announced OrderClosed must not silently restart the loop.
    function test_B2_a_reannounced_OrderClosed_does_not_resurrect_an_abandoned_replay() public noSilentFailures {
        _reserve(solverA, id, 300e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _collectLogs();
        _pullCallbacks();
        uint256 n;
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i] && inbox[i].topic0 == T_FILLED && ++n == 2) inboxDone[i] = true;
        }
        settle();
        vm.warp(ord.fillDeadline + 6);
        tick(0);
        bytes4 sel = IDestinationSettler.replayFills.selector;
        for (uint256 i; i < reactive.MAX_REPLAY_ATTEMPTS(); ++i) {
            cronOnly(3000);
            dropCallbacks(sel);
        }
        cronOnly(3000);
        assertTrue(reactive.replayAbandoned(id));
        assertEq(reactive.stuckOrders(), 0);

        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, ord.fillDeadline); // Unichain re-emits OrderClosed
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1);
        assertEq(reactive.stuckOrders(), 0, "still given up, not silently restarted");
        assertTrue(reactive.replayAbandoned(id));
    }

    function test_close_retries_back_off_exponentially() public noSilentFailures {
        vm.warp(ord.fillDeadline + 6);
        bytes4 sel = IDestinationSettler.close.selector;
        assertTrue(cronOnly(0));
        assertEq(_countCallbacks(sel), 1, "first request");
        dropCallbacks(sel);

        cronOnly(25); // 20 s after the first
        assertEq(_countCallbacks(sel), 2);
        dropCallbacks(sel);
        cronOnly(25); // only 25 s after the second: it now needs 40
        assertEq(_countCallbacks(sel), 2, "backoff doubled");
        cronOnly(20); // 45 s after the second
        assertEq(_countCallbacks(sel), 3);
        dropCallbacks(sel);
        cronOnly(60); // 60 s after the third: it now needs 80
        assertEq(_countCallbacks(sel), 3, "backoff doubled again");
        cronOnly(25);
        assertEq(_countCallbacks(sel), 4);
    }
}

