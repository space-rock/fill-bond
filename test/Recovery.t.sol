// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness, MockSystem} from "./Harness.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {Order} from "../src/lib/Types.sol";
import {IOriginSettler, IDestinationSettler} from "../src/lib/Interfaces.sol";
import {Constants} from "../src/lib/Constants.sol";
import {OriginSettler} from "../src/OriginSettler.sol";

/// @notice Lost-event recovery: every message in the system can be dropped, and funds must still converge.
contract RecoveryTest is Harness {
    // ------------------------------------------------------------------ helpers

    function _flags(bytes32 id) internal view returns (bool closeSeen, bool refunded, bool stuck) {
        (,,,,,,,,,,, closeSeen, refunded, stuck) = reactive.orders(id);
    }

    function _known(bytes32 id) internal view returns (bool exists) {
        (,,,,,,,,,, exists,,,) = reactive.orders(id);
    }

    function _registered(bytes32 id) internal view returns (bool r) {
        (,,,,,,,, r,) = dest.orders(id);
    }

    function _drainCallbacks() internal {
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done) deliverCallback(j);
        }
    }

    /// @dev Indices of undelivered Filled logs, oldest first.
    function _filledLogs() internal returns (uint256[] memory idx) {
        _collectLogs();
        _pullCallbacks();
        uint256 n;
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i] && inbox[i].topic0 == T_FILLED) n++;
        }
        idx = new uint256[](n);
        n = 0;
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i] && inbox[i].topic0 == T_FILLED) idx[n++] = i;
        }
    }

    function _threeFills(bytes32 id) internal {
        _reserve(solverA, id, 300e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
    }

    // ------------------------------------------------------- H1: lost Filled

    function test_lost_fill_is_replayed_then_refund_is_exact() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _threeFills(id);
        uint256[] memory f = _filledLogs();
        inboxDone[f[1]] = true; // seq 2 never reaches Lasna
        settle(); // seq 1 and 3 do
        assertEq(baseToken.balanceOf(solverA), 202e6, "two of three fills paid");

        vm.warp(o.fillDeadline + 6);
        tick(0); // cron -> close -> OrderClosed(fillCount 3), but only 2 fills seen
        (, bool refunded, bool stuck) = _flags(id);
        assertTrue(stuck, "closed but missing a fill");
        assertFalse(refunded);
        assertEq(reactive.stuckOrders(), 1);
        assertEq(origin.refunded(id), 0, "no refund inferred from a missing fill");
        assertEq(_cronTopic(), Constants.CRON100_TOPIC, "coarse cron keeps running to request the replay");

        tick(1); // next tick: replayFills -> FillReplayed(seq 2) -> release -> refund
        assertEq(baseToken.balanceOf(solverA), 303e6, "third fill paid exactly once");
        assertEq(origin.refunded(id), IN_AMT - 303e6);
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT);
        assertEq(reactive.stuckOrders(), 0);
        assertEq(reactive.unackedCount(), 0);
        assertEq(_cronTopic(), 0, "cron off once healed");
        assertEq(cbFailures, 0);
    }

    function test_replay_after_everything_arrived_pays_nothing_twice() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _threeFills(id);
        settle();
        uint256 releases = _countCallbacks(IOriginSettler.release.selector);
        assertEq(releases, 3);

        vm.prank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 1, 25); // all three fills re-announced
        settle();

        assertEq(_countCallbacks(IOriginSettler.release.selector), releases, "no new release callbacks");
        assertEq(baseToken.balanceOf(solverA), 303e6);
    }

    function test_late_original_after_replay_does_not_double_pay() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _threeFills(id);
        uint256[] memory f = _filledLogs();
        deliverLog(f[0]);
        deliverLog(f[2]);
        _drainCallbacks();

        vm.prank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 2, 1); // replay seq 2 first
        _collectLogs();
        _pullCallbacks();
        deliverLog(inbox.length - 1);
        _drainCallbacks();
        assertEq(baseToken.balanceOf(solverA), 303e6);
        uint256 releases = _countCallbacks(IOriginSettler.release.selector);

        deliverLog(f[1]); // the slow original finally shows up
        _drainCallbacks();
        assertEq(_countCallbacks(IOriginSettler.release.selector), releases, "seq dedupe holds");
        assertEq(baseToken.balanceOf(solverA), 303e6);
    }

    function test_replay_request_backs_off_exponentially() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _threeFills(id);
        uint256[] memory f = _filledLogs();
        inboxDone[f[1]] = true;
        settle();
        vm.warp(o.fillDeadline + 6);
        tick(0); // stuck now

        bytes4 sel = IDestinationSettler.replayFills.selector;
        assertTrue(cronOnly(1));
        assertEq(_countCallbacks(sel), 1, "first request");
        dropCallbacks(sel); // it never lands

        cronOnly(30); // wait after attempt 1 is 20 << 1 = 40 s
        assertEq(_countCallbacks(sel), 1, "too soon");
        cronOnly(11);
        assertEq(_countCallbacks(sel), 2, "second request after 41 s");
        dropCallbacks(sel);

        cronOnly(60); // wait after attempt 2 is 20 << 2 = 80 s
        assertEq(_countCallbacks(sel), 2, "backoff doubled");
        cronOnly(25);
        assertEq(_countCallbacks(sel), 3, "third request after 85 s");
    }

    // ----------------------------------------------------- H2: lost OrderClosed

    function test_lost_OrderClosed_is_reannounced_by_the_close_retry() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();

        vm.warp(o.fillDeadline + 6);
        assertTrue(cronOnly(0));
        deliverCallback(cbq.length - 1); // close lands on Unichain...
        assertEq(dropLogs(T_ORDER_CLOSED), 1); // ...but its OrderClosed never reaches Lasna
        (bool closeSeen,,) = _flags(id);
        assertFalse(closeSeen);
        assertFalse(origin.closedOut(id));

        tick(25); // cron retries close(); Unichain re-emits OrderClosed
        assertTrue(origin.closedOut(id), "refund happened");
        assertEq(origin.refunded(id), IN_AMT - 404e6);
        assertEq(reactive.awaitingClose(), 0);
        assertEq(_cronTopic(), 0, "cron stops after healing");
    }

    // ----------------------------------------------------- H3: lost OrderOpened

    function test_lost_OrderOpened_is_recovered_by_owner_reannounce() public noSilentFailures {
        Order memory o = _order(1, 600);
        bytes32 id = _open(o);
        assertEq(dropLogs(T_ORDER_OPENED), 1);
        settle();
        assertFalse(_known(id), "Lasna never heard of the order");
        assertFalse(_registered(id));

        vm.prank(solverA);
        vm.expectRevert(OriginSettler.NotEscrowOwner.selector);
        origin.reannounce(id); // strangers cannot force reactions

        vm.prank(user);
        origin.reannounce(id);
        settle();
        assertTrue(_known(id));
        assertTrue(_registered(id), "register callback followed");
    }

    // ------------------------------------------------------ H4: delivery acks

    function test_lost_release_callback_is_retried_until_acknowledged() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        _collectLogs();
        deliverLog(inbox.length - 1); // Lasna sees Filled and requests release
        assertEq(dropCallbacks(IOriginSettler.release.selector), 1); // the callback never lands
        assertEq(reactive.unackedCount(), 1);
        assertEq(baseToken.balanceOf(solverA), 0);

        bytes4 sel = IOriginSettler.release.selector;
        tick(10);
        assertEq(_countCallbacks(sel), 1, "inside the ack window: no retry");
        tick(10);
        assertEq(_countCallbacks(sel), 2, "retried once");
        assertEq(baseToken.balanceOf(solverA), 404e6, "paid exactly once");
        assertEq(reactive.unackedCount(), 0, "Released receipt cleared it");
    }

    function test_lost_refund_callback_is_retried_until_acknowledged() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();

        vm.warp(o.fillDeadline + 6);
        assertTrue(cronOnly(0));
        deliverCallback(cbq.length - 1); // close
        deliverLog(inbox.length - 1); // OrderClosed -> Lasna requests refund
        assertEq(dropCallbacks(IOriginSettler.refund.selector), 1);
        assertFalse(origin.closedOut(id));
        assertEq(reactive.unackedCount(), 1);

        tick(20);
        assertTrue(origin.closedOut(id));
        assertEq(origin.refunded(id), IN_AMT - 404e6);
        assertEq(reactive.unackedCount(), 0);
        assertEq(_cronTopic(), 0);
    }

    function test_happy_path_never_retries_a_callback() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        uint256 before_ = _countCallbacks(IOriginSettler.release.selector);
        assertEq(before_, 1);
        assertEq(reactive.unackedCount(), 0, "receipt arrived");
        vm.warp(o.fillDeadline + 6);
        tick(0);
        assertEq(_countCallbacks(IOriginSettler.release.selector), 1);
        assertEq(_countCallbacks(IOriginSettler.refund.selector), 1);
    }

    function test_unknown_and_duplicate_receipts_are_ignored() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        assertEq(reactive.unackedCount(), 0);

        // A Released log for a fillKey Lasna never requested, and a replay of one it already acknowledged.
        IReactive.LogRecord memory rec;
        rec.chainId = Constants.BASE_SEPOLIA;
        rec.contractAddress = address(origin);
        rec.topic0 = T_RELEASED;
        rec.topic1 = uint256(id);
        rec.topic2 = uint256(keccak256("never-requested"));
        rec.txHash = 111;
        vm.prank(SYS);
        reactive.react(rec);
        rec.topic2 = uint256(keccak256(abi.encode(id, uint256(1)))); // the real, already-acked fillKey
        rec.txHash = 222;
        vm.prank(SYS);
        reactive.react(rec);

        assertEq(reactive.unackedCount(), 0);
        assertEq(MockSystem(payable(SYS)).cbsLength(), 0, "nothing new requested");
    }

    // ------------------------------------------------- convergence under any loss

    uint256 internal lossWindow; // messages of each kind that can be lost
    uint256 internal lossLogN;
    uint256 internal lossCbN;

    function _lossySettle(uint256 logMask, uint256 cbMask) internal {
        _collectLogs();
        _pullCallbacks();
        for (uint256 k; k < 200; ++k) {
            bool did;
            for (uint256 i; i < inbox.length; ++i) {
                if (inboxDone[i]) continue;
                did = true;
                bool drop = lossLogN < lossWindow && ((logMask >> lossLogN) & 1) == 1;
                lossLogN++;
                if (drop) inboxDone[i] = true;
                else deliverLog(i);
            }
            for (uint256 j; j < cbq.length; ++j) {
                if (cbq[j].done) continue;
                did = true;
                bool drop = lossCbN < lossWindow && ((cbMask >> lossCbN) & 1) == 1;
                lossCbN++;
                if (drop) cbq[j].done = true;
                else deliverCallback(j);
            }
            if (!did) break;
        }
    }

    /// @dev What an operator does once the cause of a long outage is fixed: resume anything Lasna gave up on.
    function _operatorRearm(bytes32 orderId) internal {
        try reactive.rearmOrder(orderId) {} catch {}
        for (uint256 seq = 1; seq <= 8; ++seq) {
            try reactive.rearm(keccak256(abi.encode(orderId, seq))) {} catch {}
        }
        try reactive.rearm(keccak256(abi.encode("refund", orderId))) {} catch {}
    }

    /// One order, 3 solvers (A and B fill, C walks away), with a pattern of lost messages. The first `lossWindow`
    /// messages of each kind are subject to loss; after that the network is healthy.
    function _lossScenario(uint256 logMask, uint256 cbMask, bool operator) internal {
        Order memory o = _order(1, 600);
        bytes32 id = _open(o);
        _lossySettle(logMask, cbMask);

        for (uint256 k; k < 5 && !_known(id); ++k) {
            vm.warp(block.timestamp + 301);
            vm.prank(user);
            origin.reannounce(id);
            _lossySettle(logMask, cbMask);
        }

        if (_registered(id) && block.timestamp + 40 < o.fillDeadline) {
            _reserve(solverA, id, 400e6);
            _reserve(solverB, id, 250e6);
            _reserve(solverC, id, 200e6); // C walks away
            for (uint256 i; i < 4; ++i) _fill(solverA, id, 100e6);
            _fill(solverB, id, 125e6);
            _fill(solverB, id, 125e6);
            _lossySettle(logMask, cbMask);
        }

        vm.warp(o.fillDeadline + 6);
        // One cron tick per step: every retry loop advances once per tick.
        for (uint256 k; k < 300; ++k) {
            if (origin.closedOut(id) && reactive.unackedCount() == 0 && reactive.stuckOrders() == 0 && !reactive.cronOn()) {
                break;
            }
            vm.warp(block.timestamp + 3000); // beyond every backoff cap, so each tick can retry
            vm.roll(block.number + 1);
            if (operator) _operatorRearm(id);
            if (!origin.closedOut(id)) {
                vm.prank(user);
                try origin.reannounce(id) {} catch {}
            }
            _queueCron();
            _lossySettle(logMask, cbMask);
        }

        assertTrue(origin.closedOut(id), "order settled on Base");
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT, "every unit of escrow accounted for");
        assertEq(baseToken.balanceOf(address(origin)), 0, "Base escrow empty");
        assertEq(uniToken.balanceOf(address(dest)), 0, "no bonds left on Unichain");
        assertEq(reactive.unackedCount(), 0);
        assertEq(reactive.stuckOrders(), 0);
        assertEq(reactive.awaitingClose(), 0);
        assertFalse(reactive.cronOn(), "cron off once nothing is outstanding");
    }

    /// forge-config: default.fuzz.runs = 100
    /// @dev Any pattern of up to 20 lost logs and 20 lost callbacks of each kind (below the 24-attempt retry cap) heals
    ///      with no operator action at all.
    function testFuzz_up_to_20_lost_messages_of_each_kind_heal_without_an_operator(uint256 logMask, uint256 cbMask)
        public
        noSilentFailures
    {
        lossWindow = 20;
        _lossScenario(logMask, cbMask, false);
    }

    /// forge-config: default.fuzz.runs = 100
    /// @dev Past the retry cap Lasna gives up rather than bill forever; an operator re-arm then restores convergence
    ///      even when the first 64 messages of each kind are lost.
    function testFuzz_up_to_64_lost_messages_converge_once_an_operator_rearms(uint256 logMask, uint256 cbMask)
        public
        noSilentFailures
    {
        lossWindow = 64;
        _lossScenario(logMask, cbMask, true);
    }
}
