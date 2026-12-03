// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {Harness, MockSystem} from "./Harness.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {Order} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {OriginSettler} from "../src/OriginSettler.sol";
import {IDestinationSettler} from "../src/lib/Interfaces.sol";

/// @notice Branches the coverage report showed no test ever took.
contract CoverageTest is Harness {
    bytes32 internal id;
    Order internal ord;

    function setUp() public override {
        super.setUp();
        (ord, id) = _openAndRegister(1, 600);
    }

    function test_replayFills_from_zero_starts_at_the_first_fill() public noSilentFailures {
        _reserve(solverA, id, 30e6);
        _fill(solverA, id, 10e6);
        _fill(solverA, id, 10e6);
        _fill(solverA, id, 10e6);
        vm.recordLogs();
        vm.prank(UNI_PROXY);
        dest.replayFills(address(reactive), id, 0, 2); // fromSeq 0 is treated as 1
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        assertEq(uint256(abi.decode(logs[0].data, (uint256))), 10e6);
        (, , uint256 seq0) = abi.decode(logs[0].data, (uint256, address, uint256));
        (, , uint256 seq1) = abi.decode(logs[1].data, (uint256, address, uint256));
        assertEq(seq0, 1);
        assertEq(seq1, 2);
    }

    function test_reserve_and_fill_reject_a_zero_amount() public noSilentFailures {
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ZeroAmount.selector);
        dest.reserve(id, 0);
        _reserve(solverA, id, 100e6);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.ZeroAmount.selector);
        dest.fill(id, 0, solverA);
    }

    function test_fill_on_an_unregistered_order_reverts() public noSilentFailures {
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.NotRegistered.selector);
        dest.fill(keccak256("nope"), 1e6, solverA);
    }

    function test_refund_for_an_unknown_order_reverts() public noSilentFailures {
        vm.prank(BASE_PROXY);
        vm.expectRevert(OriginSettler.UnknownOrder.selector);
        origin.refund(address(reactive), keccak256("nope"), 1);
    }

    function test_every_contract_can_settle_its_own_callback_debt() public noSilentFailures {
        MockSystem(payable(UNI_PROXY)).setDebt(address(dest), 0.01 ether);
        vm.deal(address(dest), 1 ether);
        dest.coverDebt();
        assertEq(MockSystem(payable(UNI_PROXY)).paid(address(dest)), 0.01 ether);

        MockSystem(payable(SYS)).setDebt(address(reactive), 0.02 ether);
        vm.deal(address(reactive), 1 ether);
        reactive.coverDebt();
        assertEq(MockSystem(payable(SYS)).paid(address(reactive)), 0.02 ether);
    }

    function test_openAt_lists_the_orders_awaiting_close() public noSilentFailures {
        assertEq(reactive.openCount(), 1);
        assertEq(reactive.openAt(0), id);
    }

    /// With more orders than one tick can walk, the contract cannot tell which is near its deadline, so it stays fast.
    function test_more_orders_than_one_tick_can_walk_keep_the_fast_tick() public noSilentFailures {
        uint256 walk = reactive.MAX_CLOSES_PER_TICK();
        for (uint256 n = 2; n <= walk; ++n) _openAndRegister(n, 400_000);
        assertEq(reactive.openCount(), walk);
        assertEq(_cronTopic(), Constants.CRON100_TOPIC, "as many far-away orders as a tick can walk: coarse");
        _openAndRegister(walk + 1, 400_000);
        assertEq(reactive.openCount(), walk + 1);
        assertEq(_cronTopic(), Constants.CRON10_TOPIC, "one more: conservative, fast");
    }

    function _filledLog(bytes32 orderId, uint256 seq, uint256 txn) internal view returns (IReactive.LogRecord memory rec) {
        rec.chainId = Constants.UNICHAIN_SEPOLIA;
        rec.contractAddress = address(dest);
        rec.topic0 = T_FILLED;
        rec.topic1 = uint256(orderId);
        rec.topic2 = uint256(uint160(solverA));
        rec.data = abi.encode(uint256(1e6), solverA, seq);
        rec.txHash = txn;
    }

    /// The replay scan inspects at most 8 words (2048 fills) per tick. A fill missing beyond that is found on the next tick,
    /// and no replay is requested for fills we already have.
    function test_replay_scan_resumes_on_the_next_tick_when_its_budget_runs_out() public noSilentFailures {
        uint256 total = 2100;
        uint256 missing = 2099; // in the ninth bitmap word
        vm.startPrank(SYS);
        for (uint256 seq = 1; seq <= total; ++seq) {
            if (seq == missing) continue;
            reactive.react(_filledLog(id, seq, seq));
        }
        IReactive.LogRecord memory closed;
        closed.chainId = Constants.UNICHAIN_SEPOLIA;
        closed.contractAddress = address(dest);
        closed.topic0 = T_ORDER_CLOSED;
        closed.topic1 = uint256(id);
        closed.data = abi.encode(uint256(total) * 1e6, total, uint256(0));
        closed.txHash = 999_999;
        reactive.react(closed);
        vm.stopPrank();
        assertEq(reactive.stuckOrders(), 1);

        MockSystem(payable(SYS)).clearCbs(); // drop the 2099 release requests; only the cron-driven ones matter below
        IReactive.LogRecord memory tickRec;
        tickRec.chainId = block.chainid;
        tickRec.contractAddress = Constants.CRON_SOURCE;
        tickRec.topic0 = _cronTopic();
        vm.prank(SYS);
        reactive.react(tickRec); // scan budget is spent on words 0 to 7: nothing found yet, nothing requested
        assertEq(MockSystem(payable(SYS)).cbsLength(), 0, "no replay request for fills we already have");

        vm.warp(block.timestamp + 200);
        vm.prank(SYS);
        reactive.react(tickRec); // resumes at fill 2048 and finds 2099 (and also re-requests some unacknowledged releases)

        MockSystem sys = MockSystem(payable(SYS));
        uint256 replays;
        uint256 from;
        for (uint256 i; i < sys.cbsLength(); ++i) {
            MockSystem.Cb memory cb = sys.cbAt(i);
            if (_selector(cb.payload) != IDestinationSettler.replayFills.selector) continue;
            ++replays;
            bytes memory args = new bytes(cb.payload.length - 4);
            for (uint256 k; k < args.length; ++k) args[k] = cb.payload[k + 4];
            (, , from,) = abi.decode(args, (address, bytes32, uint256, uint256));
        }
        assertEq(replays, 1, "exactly one replay request");
        // 2099 receipts are overdue, yet one tick requests only a bounded number of callbacks, so it stays far inside
        // Lasna's 900k-gas cap for a reactive transaction and the backlog drains over several ticks
        assertLe(sys.cbsLength(), 10, "bounded work per tick");
        assertEq(from, missing, "for the one fill we are missing");
    }

    /// The largest order the cap allows, filled by the largest single fill the destination allows: Lasna must process it
    /// without reverting (a reverting reaction is billed and the fill would never be paid).
    function test_F1_a_filled_log_for_a_maximum_size_order_never_reverts() public noSilentFailures {
        Order memory o = _order(9, 600);
        o.inputAmount = type(uint128).max;
        o.outputAmount = type(uint128).max;
        baseToken.mint(user, type(uint128).max);
        bytes32 big = _open(o);
        settle(); // registers the order on Lasna and Unichain

        IReactive.LogRecord memory rec = _filledLog(big, 1, 424242);
        rec.data = abi.encode(uint256(type(uint96).max), solverA, uint256(1));
        vm.prank(SYS);
        reactive.react(rec);
        assertTrue(reactive.isSeen(big, 1), "processed, not reverted");
    }

    /// Documents the hazard the uint128 cap closes: if amounts this large could ever reach Lasna, the payout multiplication
    /// overflows and the reaction reverts (billed, and the fill is never paid). Base now refuses to open such orders.
    function test_F1_oversized_amounts_would_make_the_reaction_revert() public noSilentFailures {
        bytes32 big = keccak256("oversized");
        IReactive.LogRecord memory opened;
        opened.chainId = Constants.BASE_SEPOLIA;
        opened.contractAddress = address(origin);
        opened.topic0 = T_ORDER_OPENED;
        opened.topic1 = uint256(big);
        opened.topic2 = uint256(uint160(user));
        opened.data = abi.encode(uint256(2 ** 200), uint256(2 ** 200), recipient, address(uniToken), uint32(block.timestamp + 600));
        opened.txHash = 1111;
        vm.prank(SYS);
        reactive.react(opened);

        IReactive.LogRecord memory rec = _filledLog(big, 1, 2222);
        rec.data = abi.encode(uint256(type(uint96).max), solverA, uint256(1));
        vm.prank(SYS);
        vm.expectRevert(stdError.arithmeticError);
        reactive.react(rec);
    }
}

