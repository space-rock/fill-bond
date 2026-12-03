// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness, MockSystem} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";
import {FillBondReactive} from "../src/FillBondReactive.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IOriginSettler, IDestinationSettler} from "../src/lib/Interfaces.sol";

contract ReactiveTest is Harness {
    // ------------------------------------------------------------- subscriptions

    function _hasSub(uint256 chainId, address emitter, uint256 topic0) internal view returns (bool) {
        MockSystem sys = MockSystem(payable(SYS));
        for (uint256 i; i < sys.subsLength(); ++i) {
            MockSystem.Sub memory s = sys.subAt(i);
            if (s.who == address(reactive) && s.chainId == chainId && s.contractAddr == emitter && s.topic0 == topic0) {
                return true;
            }
        }
        return false;
    }

    function test_subscriptions_are_exactly_the_six_expected_never_wildcard() public view {
        MockSystem sys = MockSystem(payable(SYS));
        assertEq(sys.subsLength(), 6, "exactly six subscriptions at deployment");
        // origin (Base): the order, and the receipts for release and refund
        assertTrue(_hasSub(Constants.BASE_SEPOLIA, address(origin), T_ORDER_OPENED), "OrderOpened @ origin");
        assertTrue(_hasSub(Constants.BASE_SEPOLIA, address(origin), T_RELEASED), "Released @ origin");
        assertTrue(_hasSub(Constants.BASE_SEPOLIA, address(origin), T_REFUNDED), "Refunded @ origin");
        // destination (Unichain): fills, replayed fills, and the close
        assertTrue(_hasSub(Constants.UNICHAIN_SEPOLIA, address(dest), T_FILLED), "Filled @ dest");
        assertTrue(_hasSub(Constants.UNICHAIN_SEPOLIA, address(dest), T_FILL_REPLAYED), "FillReplayed @ dest");
        assertTrue(_hasSub(Constants.UNICHAIN_SEPOLIA, address(dest), T_ORDER_CLOSED), "OrderClosed @ dest");
        // never a wildcard in any position
        uint256 ignore = Constants.REACTIVE_IGNORE;
        for (uint256 i; i < sys.subsLength(); ++i) {
            MockSystem.Sub memory sub = sys.subAt(i);
            assertTrue(sub.chainId != 0 && sub.contractAddr != address(0) && sub.topic0 != ignore, "no wildcard chain/contract/topic0");
            assertEq(sub.topic1, ignore);
            assertEq(sub.topic2, ignore);
            assertEq(sub.topic3, ignore);
        }
    }

    function test_init_only_owner_and_once() public noSilentFailures {
        FillBondReactive r = new FillBondReactive(1, 2);
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(FillBondReactive.NotOwner.selector);
        r.init(address(1), address(2));
        r.init(address(1), address(2));
        vm.expectRevert(FillBondReactive.AlreadyInited.selector);
        r.init(address(1), address(2));
    }

    function test_react_only_system() public noSilentFailures {
        IReactive.LogRecord memory rec;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYS));
        reactive.react(rec);
    }

    function test_unrelated_and_forged_logs_fall_through() public noSilentFailures {
        IReactive.LogRecord memory rec;
        rec.chainId = Constants.UNICHAIN_SEPOLIA;
        rec.contractAddress = makeAddr("forger"); // not the settler
        rec.topic0 = uint256(keccak256("Filled(bytes32,address,uint256,address,uint256)"));
        rec.topic1 = uint256(keccak256("order"));
        rec.data = abi.encode(uint256(1e6), address(1), uint256(1));
        vm.prank(SYS);
        reactive.react(rec); // must not revert, must not queue anything
        assertEq(MockSystem(payable(SYS)).cbsLength(), 0);
    }

    function _forged(uint256 chainId, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, bytes memory data)
        internal
        pure
        returns (IReactive.LogRecord memory rec)
    {
        rec.chainId = chainId;
        rec.contractAddress = emitter;
        rec.topic0 = topic0;
        rec.topic1 = topic1;
        rec.topic2 = topic2;
        rec.data = data;
        rec.txHash = uint256(keccak256(abi.encode("forged", topic0, emitter)));
    }

    /// Events are only believed when they come from the exact settler on the exact chain. The order must be a *known*
    /// one, otherwise the handler would ignore the log for an unrelated reason and the address check would go untested.
    function test_forged_logs_for_a_known_order_are_ignored() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        address forger = makeAddr("forger");

        // a second order whose release never lands, so there is a real pending receipt to attack
        (, bytes32 id2) = _openAndRegister(2, 600);
        _reserve(solverA, id2, 100e6);
        _fill(solverA, id2, 10e6);
        _collectLogs();
        deliverLog(inbox.length - 1);
        dropCallbacks(IOriginSettler.release.selector);
        bytes32 key2 = keccak256(abi.encode(id2, uint256(1)));
        assertEq(reactive.unackedCount(), 1);

        vm.startPrank(SYS);
        // Filled for the known order from a contract that is not the destination settler
        reactive.react(_forged(Constants.UNICHAIN_SEPOLIA, forger, T_FILLED, uint256(id2), uint256(uint160(solverA)), abi.encode(uint256(5e6), solverA, uint256(2))));
        // OrderClosed for the known order from the wrong contract
        reactive.react(_forged(Constants.UNICHAIN_SEPOLIA, forger, T_ORDER_CLOSED, uint256(id2), 0, abi.encode(uint256(0), uint256(0), uint256(0))));
        // a Released receipt for the pending fillKey from the wrong contract on the origin chain
        reactive.react(_forged(Constants.BASE_SEPOLIA, forger, T_RELEASED, uint256(id2), uint256(key2), abi.encode(uint256(1))));
        // OrderOpened for a brand-new order from the wrong contract on the origin chain
        bytes32 fake = keccak256("fake-order");
        reactive.react(_forged(Constants.BASE_SEPOLIA, forger, T_ORDER_OPENED, uint256(fake), uint256(uint160(forger)), abi.encode(uint256(1e6), uint256(1e6), forger, address(uniToken), uint32(block.timestamp + 600))));
        // right address, wrong chain
        reactive.react(_forged(Constants.BASE_SEPOLIA, address(dest), T_FILLED, uint256(id2), uint256(uint160(solverA)), abi.encode(uint256(5e6), solverA, uint256(3))));
        vm.stopPrank();

        assertFalse(reactive.isSeen(id2, 2), "forged Filled must not count");
        assertFalse(reactive.isSeen(id2, 3), "wrong-chain Filled must not count");
        (,,,,,,,,,,, bool closeSeen,,) = reactive.orders(id2);
        assertFalse(closeSeen, "forged OrderClosed must not close the order");
        assertEq(reactive.unackedCount(), 1, "forged receipt must not clear a pending callback");
        (,,,,,,,,,, bool fakeExists,,,) = reactive.orders(fake);
        assertFalse(fakeExists, "forged OrderOpened must not create an order");
        assertEq(MockSystem(payable(SYS)).cbsLength(), 0, "and nothing was requested");
    }

    // ------------------------------------------------------------------- L1

    function test_L1_order_opened_registers_on_destination() public noSilentFailures {
        Order memory o = _order(1, 600);
        bytes32 id = _open(o);
        settle();
        (,,,,,,,, bool registered,) = dest.orders(id);
        assertTrue(registered);
        (,,,,,,,,,, bool exists,,,) = reactive.orders(id);
        assertTrue(exists);
        assertEq(cbFailures, 0);
    }

    // ------------------------------------------------------------------- L2

    function test_L2_fill_repays_solver_on_origin() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        assertEq(baseToken.balanceOf(solverA), 404e6);
        assertEq(origin.released(id), 404e6);
        assertEq(cbFailures, 0);
    }

    function test_duplicate_Filled_log_pays_once() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        uint256 cbsBefore = cbq.length;
        // re-deliver the Filled log (the one that matched the Filled subscription)
        uint256 filledIdx = type(uint256).max;
        uint256 filledTopic = uint256(keccak256("Filled(bytes32,address,uint256,address,uint256)"));
        for (uint256 i; i < inbox.length; ++i) {
            if (inbox[i].topic0 == filledTopic) filledIdx = i;
        }
        assertTrue(filledIdx != type(uint256).max);
        redeliverLog(filledIdx);
        settle();
        assertEq(cbq.length, cbsBefore, "dedupe: no new callback");
        assertEq(baseToken.balanceOf(solverA), 404e6);
    }

    function test_duplicate_release_callback_is_idempotent_on_origin() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 400e6);
        settle();
        // replay the release callback itself
        for (uint256 i; i < cbq.length; ++i) {
            if (_selector(cbq[i].payload) == IOriginSettler.release.selector) cbq[i].done = false;
        }
        settle();
        assertEq(baseToken.balanceOf(solverA), 404e6);
    }

    // ------------------------------------------------------------------- L3

    function test_L3_cron_closes_after_deadline_and_retries_when_clock_is_early() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        assertEq(_cronTopic(), Constants.CRON100_TOPIC, "coarse cron while waiting for a far deadline");

        // clock mismatch: close lands early on Unichain -> no-op, no revert
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, o.fillDeadline);
        (,,,,,,,,, bool closed) = dest.orders(id);
        assertFalse(closed);

        // before deadline+grace the reactive contract stays quiet
        tick(100);
        assertEq(_countCallbacks(IDestinationSettler.close.selector), 0);

        // past deadline + grace: close is requested and lands
        vm.warp(o.fillDeadline + 6);
        tick(0);
        assertEq(_countCallbacks(IDestinationSettler.close.selector), 1);
        (,,,,,,,,, closed) = dest.orders(id);
        assertTrue(closed);
        assertEq(cbFailures, 0);
    }

    function test_cron_unsubscribed_when_no_open_orders() public noSilentFailures {
        (Order memory o,) = _openAndRegister(1, 600);
        assertTrue(_cronTopic() != 0);
        vm.warp(o.fillDeadline + 6);
        tick(0); // close -> OrderClosed -> refund -> order leaves `open`
        assertEq(reactive.openCount(), 0);
        assertEq(_cronTopic(), 0, "cron off when idle");
        assertFalse(tick(10), "no tick delivered without a subscription");
    }

    function test_cron_close_retry_is_rate_limited() public noSilentFailures {
        (Order memory o,) = _openAndRegister(1, 600);
        vm.warp(o.fillDeadline + 6);

        // Deliver cron logs to Lasna only (callbacks stay queued): models a close that never lands.
        _cronOnly();
        assertEq(_countCallbacks(IDestinationSettler.close.selector), 1);

        vm.warp(block.timestamp + 10); // inside CLOSE_RETRY (20s): no duplicate
        _cronOnly();
        assertEq(_countCallbacks(IDestinationSettler.close.selector), 1);

        vm.warp(block.timestamp + 15); // 25s after the first attempt: retry allowed
        _cronOnly();
        assertEq(_countCallbacks(IDestinationSettler.close.selector), 2);
    }

    function _cronOnly() internal {
        assertTrue(_queueCron());
        deliverLog(inbox.length - 1);
    }

    // ------------------------------------------------------------------- L4

    function test_L4_OrderClosed_before_last_Filled_refund_waits_then_is_correct() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 400e6);
        _fill(solverA, id, 100e6);
        _fill(solverA, id, 300e6);
        vm.warp(o.fillDeadline + 1);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, o.fillDeadline); // slashes nothing: A fully filled
        _collectLogs();

        // inbox now holds: Filled#1, Filled#2, OrderClosed. Deliver in a hostile order: Closed, Filled#1, Filled#2.
        uint256 f1 = type(uint256).max;
        uint256 f2 = type(uint256).max;
        uint256 cl = type(uint256).max;
        uint256 filledTopic = uint256(keccak256("Filled(bytes32,address,uint256,address,uint256)"));
        uint256 closedTopic = uint256(keccak256("OrderClosed(bytes32,uint256,uint256,uint256)"));
        for (uint256 i; i < inbox.length; ++i) {
            if (inboxDone[i]) continue;
            if (inbox[i].topic0 == closedTopic) cl = i;
            else if (inbox[i].topic0 == filledTopic) {
                if (f1 == type(uint256).max) f1 = i;
                else f2 = i;
            }
        }
        deliverLog(cl);
        _drainCallbacks();
        assertEq(origin.refunded(id), 0, "refund must wait for the missing fills");
        assertEq(reactive.openCount(), 1);

        deliverLog(f1);
        _drainCallbacks();
        assertEq(origin.refunded(id), 0, "still one fill short");

        deliverLog(f2);
        _drainCallbacks();
        assertEq(origin.released(id), 404e6, "payouts");
        assertEq(origin.refunded(id), IN_AMT - 404e6, "refund = input - sum(payouts)");
        assertTrue(origin.closedOut(id));
        assertEq(reactive.openCount(), 0);
        assertEq(cbFailures, 0);
    }

    function test_refund_rounding_dust_goes_to_user() public noSilentFailures {
        // 1010 in / 1000 out; a 3 base-unit fill pays floor(3 * 1010 / 1000) = 3, leaving the rounding dust to the refund
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, 10e6);
        _fill(solverA, id, 3);
        vm.warp(o.fillDeadline + 6);
        settle();
        tick(0);
        assertEq(origin.released(id), 3, "solver repaid floor(3 * 1.01) = 3");
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT, "everything accounted, nothing stranded");
        assertEq(baseToken.balanceOf(address(origin)), 0);
    }

    // helper: deliver only callbacks (not logs), in order
    function _drainCallbacks() internal {
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done) deliverCallback(j);
        }
    }
}
