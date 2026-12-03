// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Vm.sol";
import {Harness} from "./Harness.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {Order} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";

/// @dev A system contract that, like the real one, only *emits* a CallbackRequest event for each callback (the harness's
/// MockSystem stores every payload, which makes reaction gas in tests several times too high to say anything about the cap).
contract EventSystem {
    event CallbackRequest(uint256 indexed chainId, address indexed sender, address indexed recipient, uint8 version, bytes configuration);

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        emit CallbackRequest(c.chainId, msg.sender, c.recipient, 0, abi.encode(c));
    }
}

/// @notice A reactive transaction is capped at 900,000 gas on Lasna; one that exceeds it fails, is still billed, and cannot
/// drain its own backlog. Every reaction (and the worst-case cron tick) must therefore stay far below that, and these tests
/// fail if a change pushes any of them past half the cap. Live measurements on Lasna are in the README.
contract GasTest is Harness {
    uint256 internal constant HALF_CAP = 450_000;
    bytes32 internal constant CB_REQUEST = keccak256("CallbackRequest(uint256,address,address,uint8,bytes)");
    uint256 internal txn;

    function setUp() public override {
        super.setUp();
        vm.etch(SYS, address(new EventSystem()).code); // from here on, callbacks are events, as on the real system
    }

    // --------------------------------------------------------------- forged inbound logs

    function _log(uint256 chainId, address emitter, uint256 t0, uint256 t1, uint256 t2, bytes memory data)
        internal
        returns (IReactive.LogRecord memory rec)
    {
        rec.chainId = chainId;
        rec.contractAddress = emitter;
        rec.topic0 = t0;
        rec.topic1 = t1;
        rec.topic2 = t2;
        rec.data = data;
        rec.txHash = ++txn;
    }

    function _opened(bytes32 id, uint32 deadline) internal returns (IReactive.LogRecord memory) {
        return _log(
            Constants.BASE_SEPOLIA, address(origin), T_ORDER_OPENED, uint256(id), uint256(uint160(user)),
            abi.encode(IN_AMT, OUT_AMT, recipient, address(uniToken), deadline)
        );
    }

    function _filled(bytes32 id, uint256 seq) internal returns (IReactive.LogRecord memory) {
        return _log(
            Constants.UNICHAIN_SEPOLIA, address(dest), T_FILLED, uint256(id), uint256(uint160(solverA)),
            abi.encode(uint256(1e6), solverA, seq)
        );
    }

    function _closed(bytes32 id, uint256 fills) internal returns (IReactive.LogRecord memory) {
        return _log(
            Constants.UNICHAIN_SEPOLIA, address(dest), T_ORDER_CLOSED, uint256(id), 0,
            abi.encode(fills * 1e6, fills, uint256(0))
        );
    }

    function _released(bytes32 id, bytes32 key) internal returns (IReactive.LogRecord memory) {
        return _log(Constants.BASE_SEPOLIA, address(origin), T_RELEASED, uint256(id), uint256(key), abi.encode(uint256(1)));
    }

    function _cron() internal returns (IReactive.LogRecord memory rec) {
        rec.chainId = block.chainid;
        rec.contractAddress = Constants.CRON_SOURCE;
        rec.topic0 = Constants.CRON10_TOPIC;
        rec.txHash = ++txn;
    }

    function _react(IReactive.LogRecord memory rec) internal returns (uint256 used, uint256 callbacks) {
        vm.recordLogs();
        vm.prank(SYS);
        uint256 g = gasleft();
        reactive.react(rec);
        used = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == CB_REQUEST) callbacks++;
        }
    }

    function _assertUnderCap(string memory what, uint256 used) internal {
        emit log_named_uint(string.concat("gas: ", what), used);
        assertLt(used, HALF_CAP, string.concat(what, " must stay under half of Lasna's 900k reaction cap"));
    }

    // ------------------------------------------------------------------- single reactions

    function test_every_single_reaction_stays_under_half_the_gas_cap() public {
        bytes32 id = keccak256("gas-order");
        uint256 g;

        (g,) = _react(_opened(id, uint32(block.timestamp + 600)));
        _assertUnderCap("OrderOpened -> register (also subscribes cron)", g);

        (g,) = _react(_filled(id, 1));
        _assertUnderCap("Filled #1 -> release (new bitmap word, new pending receipt)", g);
        (g,) = _react(_filled(id, 2));
        _assertUnderCap("Filled #2 -> release", g);

        (g,) = _react(_released(id, keccak256(abi.encode(id, uint256(1)))));
        _assertUnderCap("Released receipt", g);

        (g,) = _react(_closed(id, 2));
        _assertUnderCap("OrderClosed -> refund", g);
    }

    // ------------------------------------------------------------------- the worst cron tick

    /// Five overdue orders (five close requests) and more than five overdue receipts (five retries): the tick's full
    /// budget, which is the most callback requests one tick can make.
    function test_the_worst_case_cron_tick_stays_under_half_the_gas_cap() public {
        for (uint256 n = 1; n <= 6; ++n) {
            bytes32 oid = keccak256(abi.encode("tick-order", n));
            _react(_opened(oid, uint32(block.timestamp + 60)));
            for (uint256 s = 1; s <= 3; ++s) _react(_filled(oid, s)); // 18 pending receipts, none acknowledged
        }
        vm.warp(block.timestamp + 5000); // every order is overdue and every receipt is due for a retry

        (uint256 used, uint256 callbacks) = _react(_cron());
        emit log_named_uint("gas: worst-case cron tick", used);
        emit log_named_uint("callback requests in that tick", callbacks);
        assertLe(callbacks, 10, "a tick makes at most 5 close/replay requests plus 5 receipt retries");
        assertGt(callbacks, 5, "the scenario really exercises both queues");
        assertLt(used, HALF_CAP, "a worst-case tick must stay under half of Lasna's 900k reaction cap");
    }

    /// The replay scan inspects a bounded number of bitmap words per tick: even with 2100 fills it stays cheap.
    function test_a_replay_scan_tick_with_2100_fills_stays_under_half_the_gas_cap() public {
        bytes32 id = keccak256("scan-order");
        _react(_opened(id, uint32(block.timestamp + 600)));
        for (uint256 seq = 1; seq <= 2100; ++seq) {
            if (seq == 2099) continue;
            vm.prank(SYS);
            reactive.react(_filled(id, seq));
        }
        _react(_closed(id, 2100));
        _react(_cron()); // spends the scan budget on words 0 to 7
        vm.warp(block.timestamp + 5000);
        (uint256 used,) = _react(_cron()); // finds the gap
        _assertUnderCap("replay tick across a 2100-fill order", used);
    }
}
