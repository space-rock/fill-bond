// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness, MockSystem} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";
import {IDestinationSettler, IOriginSettler} from "../src/lib/Interfaces.sol";

/// @notice Cron is billed on every tick, so it must be off when idle, coarse while waiting, and fast only near a deadline.
contract CronTest is Harness {
    function test_coarse_while_waiting_then_fast_near_the_deadline_then_off() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 1000);
        assertEq(_cronTopic(), Constants.CRON100_TOPIC, "far deadline: Cron100");

        tick(500); // 500 s left: still far
        assertEq(_cronTopic(), Constants.CRON100_TOPIC);

        tick(400); // 100 s left: inside NEAR (150 s), so the next ticks must be fast
        assertEq(_cronTopic(), Constants.CRON10_TOPIC, "near the deadline: Cron10");

        _reserve(solverA, id, 400e6);
        vm.warp(o.fillDeadline + 6);
        tick(0); // fast tick: close -> OrderClosed -> refund
        assertTrue(origin.closedOut(id));
        assertEq(_cronTopic(), 0, "nothing outstanding: cron off");
    }

    function test_short_window_is_fast_from_the_start() public noSilentFailures {
        _openAndRegister(1, 120); // deadline within NEAR of opening
        assertEq(_cronTopic(), Constants.CRON10_TOPIC);
    }

    function test_each_cron_mode_switch_unsubscribes_the_other_topic() public noSilentFailures {
        _openAndRegister(1, 1000);
        // exactly one cron subscription at any time
        assertEq(_cronSubs(), 1);
        tick(900);
        assertEq(_cronSubs(), 1);
        assertEq(_cronTopic(), Constants.CRON10_TOPIC);
    }

    function test_retries_use_the_coarse_tick_and_only_a_near_deadline_forces_the_fast_one() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        _collectLogs();
        deliverLog(inbox.length - 1); // Lasna requests release
        dropCallbacks(IOriginSettler.release.selector); // which never lands
        assertEq(reactive.unackedCount(), 1);

        // far from the deadline, a pending retry keeps the coarse tick, never the fast one
        for (uint256 i; i < 3; ++i) {
            cronOnly(20);
            dropCallbacks(IOriginSettler.release.selector);
            assertEq(_cronTopic(), Constants.CRON100_TOPIC, "retrying early: coarse");
        }

        // inside NEAR of the deadline the fast tick takes over, retry or not
        vm.warp(o.fillDeadline - 100);
        assertTrue(cronOnly(1));
        assertEq(_cronTopic(), Constants.CRON10_TOPIC, "near the deadline: fast");

        // from here everything lands: close, refund, and the outstanding release retry
        vm.warp(o.fillDeadline + 6);
        tick(0);
        settle();
        assertTrue(origin.closedOut(id));
        assertEq(reactive.unackedCount(), 0);
        assertEq(_cronTopic(), 0, "nothing outstanding: cron off");
    }

    function test_close_waits_for_the_grace_period() public noSilentFailures {
        (Order memory o,) = _openAndRegister(1, 600);
        bytes4 sel = IDestinationSettler.close.selector;
        vm.warp(o.fillDeadline + 3); // past the deadline but inside CLOSE_GRACE (5 s)
        assertTrue(cronOnly(0));
        assertEq(_countCallbacks(sel), 0, "no close request inside the grace period");
        assertTrue(cronOnly(3)); // deadline + 6
        assertEq(_countCallbacks(sel), 1, "close requested once the grace has passed");
    }

    // ------------------------------------------------ replay scan across bitmap words

    function test_replay_scan_crosses_256_fill_words() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 3000);
        _reserve(solverA, id, 300e6);
        for (uint256 i; i < 300; ++i) _fill(solverA, id, 1e6);

        // drop Filled logs for seq 5 (word 0) and seq 260 (word 1); everything else reaches Lasna
        _collectLogs();
        _pullCallbacks();
        uint256 n;
        for (uint256 i; i < inbox.length; ++i) {
            if (inboxDone[i] || inbox[i].topic0 != T_FILLED) continue;
            ++n;
            if (n == 5 || n == 260) inboxDone[i] = true;
        }
        settle();
        assertFalse(reactive.isSeen(id, 5));
        assertTrue(reactive.isSeen(id, 6));
        assertFalse(reactive.isSeen(id, 260));
        assertTrue(reactive.isSeen(id, 259));
        assertTrue(reactive.isSeen(id, 261));

        vm.warp(o.fillDeadline + 6);
        tick(0); // close; 298 of 300 seen -> stuck
        assertEq(reactive.stuckOrders(), 1);

        bytes4 sel = IDestinationSettler.replayFills.selector;
        assertTrue(cronOnly(1));
        assertEq(_countCallbacks(sel), 1);
        assertEq(_replayFrom(0), 5, "first request starts at the first missing fill, not at 1");
        _drainCallbacks(); // replay 5..29 lands; 5 is now seen
        settle();
        assertTrue(reactive.isSeen(id, 5));

        cronOnly(1000); // backoff elapsed
        assertEq(_countCallbacks(sel), 2);
        assertEq(_replayFrom(1), 260, "scan skipped the 254 seen fills in between and crossed the word boundary");
        _drainCallbacks();
        settle();

        assertEq(baseToken.balanceOf(solverA), 303e6 + 0, "300 fills x 1.01 = 303");
        assertTrue(origin.closedOut(id));
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT);
        assertEq(reactive.stuckOrders(), 0);
    }

    // ----------------------------------------------------------------- helpers

    function _cronSubs() internal view returns (uint256 n) {
        MockSystem sys = MockSystem(payable(SYS));
        for (uint256 i; i < sys.subsLength(); ++i) {
            MockSystem.Sub memory s = sys.subAt(i);
            if (s.who == address(reactive) && s.contractAddr == Constants.CRON_SOURCE) n++;
        }
    }

    function _drainCallbacks() internal {
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done) deliverCallback(j);
        }
    }

    /// @dev fromSeq argument of the idx-th replayFills callback request.
    function _replayFrom(uint256 idx) internal view returns (uint256 from) {
        uint256 seen;
        for (uint256 j; j < cbq.length; ++j) {
            if (_selector(cbq[j].payload) != IDestinationSettler.replayFills.selector) continue;
            if (seen++ == idx) {
                bytes memory p = cbq[j].payload;
                bytes memory args = new bytes(p.length - 4);
                for (uint256 k; k < args.length; ++k) args[k] = p[k + 4];
                (, , from,) = abi.decode(args, (address, bytes32, uint256, uint256));
                return from;
            }
        }
    }
}
