// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {OriginSettler} from "../src/OriginSettler.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {FillBondReactive} from "../src/FillBondReactive.sol";
import {Order, OrderLib} from "../src/lib/Types.sol";
import {Constants} from "../src/lib/Constants.sol";

/// @dev Stands in for the Reactive system contract (0x8888..) and for both callback proxies.
contract MockSystem {
    struct Sub {
        address who;
        uint256 chainId;
        address contractAddr;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    struct Cb {
        address from;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Sub[] internal _subs;
    Cb[] internal _cbs;
    mapping(address => uint256) public debts;
    mapping(address => uint256) public paid;

    receive() external payable {
        paid[msg.sender] += msg.value;
    }

    function debt(address c) external view returns (uint256) {
        return debts[c];
    }

    function setDebt(address c, uint256 d) external {
        debts[c] = d;
    }

    function subscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        _subs.push(Sub(msg.sender, c, a, t0, t1, t2, t3));
    }

    function unsubscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        for (uint256 i; i < _subs.length; ++i) {
            Sub memory s = _subs[i];
            if (
                s.who == msg.sender && s.chainId == c && s.contractAddr == a && s.topic0 == t0 && s.topic1 == t1
                    && s.topic2 == t2 && s.topic3 == t3
            ) {
                _subs[i] = _subs[_subs.length - 1];
                _subs.pop();
                return;
            }
        }
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        _cbs.push(Cb(msg.sender, cfg.chainId, cfg.recipient, cfg.gasLimit, cfg.payload));
    }

    function subsLength() external view returns (uint256) {
        return _subs.length;
    }

    function subAt(uint256 i) external view returns (Sub memory) {
        return _subs[i];
    }

    function cbsLength() external view returns (uint256) {
        return _cbs.length;
    }

    function cbAt(uint256 i) external view returns (Cb memory) {
        return _cbs[i];
    }

    function clearCbs() external {
        delete _cbs;
    }
}

/// @notice Local "Reactive": turns emitted logs into LogRecords for react(), executes requested callbacks
/// through the (mock) proxies after overwriting the first argument with the reactive address, like the real proxy.
abstract contract Harness is Test {
    using OrderLib for Order;

    address internal constant SYS = Constants.SYSTEM;
    address internal constant BASE_PROXY = Constants.BASE_PROXY;
    address internal constant UNI_PROXY = Constants.UNICHAIN_PROXY;

    struct PendingCb {
        uint256 chainId;
        address target;
        uint64 gas;
        bytes payload;
        bool done;
    }

    MockUSDC internal baseToken; // input token (Base)
    MockUSDC internal uniToken; // output token (Unichain)
    OriginSettler internal origin;
    DestinationSettler internal dest;
    FillBondReactive internal reactive;

    address internal user = makeAddr("user");
    address internal recipient = makeAddr("recipient");
    address internal solverA = makeAddr("solverA");
    address internal solverB = makeAddr("solverB");
    address internal solverC = makeAddr("solverC");

    IReactive.LogRecord[] internal inbox;
    bool[] internal inboxDone;
    PendingCb[] internal cbq;
    uint256 internal cbFailures;
    bytes internal lastRevertData; // revert data of the most recent callback that failed
    uint256 internal logCounter;
    mapping(address => uint256) internal chainOf;
    mapping(uint256 => address) internal proxyOf;

    uint256 internal constant T_ORDER_OPENED =
        uint256(keccak256("OrderOpened(bytes32,address,uint256,uint256,address,address,uint32)"));
    uint256 internal constant T_RELEASED = uint256(keccak256("Released(bytes32,bytes32,address,uint256)"));
    uint256 internal constant T_REFUNDED = uint256(keccak256("Refunded(bytes32,address,uint256)"));
    uint256 internal constant T_FILLED = uint256(keccak256("Filled(bytes32,address,uint256,address,uint256)"));
    uint256 internal constant T_FILL_REPLAYED = uint256(keccak256("FillReplayed(bytes32,uint256,address,uint256)"));
    uint256 internal constant T_ORDER_CLOSED = uint256(keccak256("OrderClosed(bytes32,uint256,uint256,uint256)"));

    uint256 internal constant IN_AMT = 1010e6;
    uint256 internal constant OUT_AMT = 1000e6;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        address mock = address(new MockSystem());
        vm.etch(SYS, mock.code);
        vm.etch(BASE_PROXY, mock.code);
        vm.etch(UNI_PROXY, mock.code);
        proxyOf[Constants.BASE_SEPOLIA] = BASE_PROXY;
        proxyOf[Constants.UNICHAIN_SEPOLIA] = UNI_PROXY;

        baseToken = new MockUSDC();
        uniToken = new MockUSDC();

        reactive = new FillBondReactive(Constants.BASE_SEPOLIA, Constants.UNICHAIN_SEPOLIA);
        origin = new OriginSettler(IPayable(payable(BASE_PROXY)), address(reactive));
        dest = new DestinationSettler(IPayable(payable(UNI_PROXY)), address(reactive));
        reactive.init(address(origin), address(dest));

        chainOf[address(origin)] = Constants.BASE_SEPOLIA;
        chainOf[address(dest)] = Constants.UNICHAIN_SEPOLIA;
        chainOf[address(reactive)] = Constants.LASNA;

        baseToken.mint(user, 1_000_000e6);
        vm.prank(user);
        baseToken.approve(address(origin), type(uint256).max);

        address[3] memory solvers = [solverA, solverB, solverC];
        for (uint256 i; i < 3; ++i) {
            uniToken.mint(solvers[i], 1_000_000e6);
            vm.prank(solvers[i]);
            uniToken.approve(address(dest), type(uint256).max);
        }
        vm.recordLogs();
    }

    // --------------------------------------------------------- expected errors

    /// @dev A callback function called by something other than the callback proxy.
    function _notProxy(address caller, address proxy) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, caller, proxy);
    }

    /// @dev A callback arriving through the proxy but claiming to come from a reactive contract we did not authorise.
    function _wrongSender(address got) internal view returns (bytes memory) {
        return abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, got, address(reactive));
    }

    /// @dev The simulated network swallows callback reverts (as the real one does: a CallbackFailure event). Without this
    ///      check a callback that silently reverts could hide behind assertions that happen to still pass.
    modifier noSilentFailures() {
        _;
        assertEq(cbFailures, 0, "a callback reverted silently");
    }

    // ------------------------------------------------------------ order helpers

    function _order(uint256 nonce, uint32 windowSecs) internal view returns (Order memory o) {
        o = Order({
            user: user,
            inputToken: address(baseToken),
            inputAmount: IN_AMT,
            outputToken: address(uniToken),
            outputAmount: OUT_AMT,
            recipient: recipient,
            fillDeadline: uint32(block.timestamp) + windowSecs,
            nonce: nonce
        });
    }

    function _open(Order memory o) internal returns (bytes32 id) {
        vm.prank(user);
        id = origin.open(o);
    }

    /// @dev open + deliver everything (register lands on the destination).
    function _openAndRegister(uint256 nonce, uint32 windowSecs) internal returns (Order memory o, bytes32 id) {
        o = _order(nonce, windowSecs);
        id = _open(o);
        settle();
    }

    function _reserve(address solver, bytes32 id, uint256 amt) internal {
        vm.prank(solver);
        dest.reserve(id, amt);
    }

    function _fill(address solver, bytes32 id, uint256 amt) internal {
        vm.prank(solver);
        dest.fill(id, amt, solver);
    }

    // ------------------------------------------------------- simulated network

    function _matches(IReactive.LogRecord memory rec) internal view returns (bool) {
        MockSystem sys = MockSystem(payable(SYS));
        uint256 ignore = Constants.REACTIVE_IGNORE;
        uint256 n = sys.subsLength();
        for (uint256 i; i < n; ++i) {
            MockSystem.Sub memory s = sys.subAt(i);
            if (s.who != address(reactive)) continue;
            if (s.chainId != 0 && s.chainId != rec.chainId) continue;
            if (s.contractAddr != address(0) && s.contractAddr != rec.contractAddress) continue;
            if (s.topic0 != ignore && s.topic0 != rec.topic0) continue;
            if (s.topic1 != ignore && s.topic1 != rec.topic1) continue;
            if (s.topic2 != ignore && s.topic2 != rec.topic2) continue;
            if (s.topic3 != ignore && s.topic3 != rec.topic3) continue;
            return true;
        }
        return false;
    }

    function _collectLogs() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            uint256 cid = chainOf[logs[i].emitter];
            if (cid == 0 || logs[i].topics.length == 0) continue;
            IReactive.LogRecord memory rec = IReactive.LogRecord({
                chainId: cid,
                contractAddress: logs[i].emitter,
                topic0: uint256(logs[i].topics[0]),
                topic1: logs[i].topics.length > 1 ? uint256(logs[i].topics[1]) : 0,
                topic2: logs[i].topics.length > 2 ? uint256(logs[i].topics[2]) : 0,
                topic3: logs[i].topics.length > 3 ? uint256(logs[i].topics[3]) : 0,
                data: logs[i].data,
                blockNumber: block.number,
                opCode: logs[i].topics.length,
                blockHash: uint256(blockhash(block.number - 1)),
                txHash: uint256(keccak256(abi.encode("tx", ++logCounter))),
                logIndex: 0
            });
            if (_matches(rec)) {
                inbox.push(rec);
                inboxDone.push(false);
            }
        }
    }

    function _pullCallbacks() internal {
        MockSystem sys = MockSystem(payable(SYS));
        uint256 n = sys.cbsLength();
        for (uint256 i; i < n; ++i) {
            MockSystem.Cb memory c = sys.cbAt(i);
            cbq.push(PendingCb(c.chainId, c.recipient, c.gasLimit, c.payload, false));
        }
        if (n > 0) sys.clearCbs();
    }

    /// @dev The cron topic the reactive contract is currently subscribed to (Cron10 or Cron100), or 0 if none.
    function _cronTopic() internal view returns (uint256) {
        MockSystem sys = MockSystem(payable(SYS));
        for (uint256 i; i < sys.subsLength(); ++i) {
            MockSystem.Sub memory s = sys.subAt(i);
            if (s.who == address(reactive) && s.contractAddr == Constants.CRON_SOURCE) return s.topic0;
        }
        return 0;
    }

    /// @dev Queue a cron tick on whichever cron topic the reactive contract is subscribed to (none: no tick).
    function _queueCron() internal returns (bool) {
        uint256 cronTopic = _cronTopic();
        if (cronTopic == 0) return false;
        IReactive.LogRecord memory rec = IReactive.LogRecord({
            chainId: block.chainid, // contract subscribes with block.chainid (the reactive network itself)
            contractAddress: Constants.CRON_SOURCE,
            topic0: cronTopic,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(block.number),
            blockNumber: block.number,
            opCode: 1,
            blockHash: 0,
            txHash: uint256(keccak256(abi.encode("cron", ++logCounter))),
            logIndex: 0
        });
        if (!_matches(rec)) return false;
        inbox.push(rec);
        inboxDone.push(false);
        return true;
    }

    function deliverLog(uint256 i) internal {
        require(!inboxDone[i], "log already delivered");
        inboxDone[i] = true;
        vm.prank(SYS);
        reactive.react(inbox[i]);
        _collectLogs();
        _pullCallbacks();
    }

    /// @dev Re-deliver an already delivered log (dedupe test).
    function redeliverLog(uint256 i) internal {
        vm.prank(SYS);
        reactive.react(inbox[i]);
        _collectLogs();
        _pullCallbacks();
    }

    function deliverCallback(uint256 i) internal returns (bool ok) {
        PendingCb storage c = cbq[i];
        require(!c.done, "cb already delivered");
        c.done = true;
        bytes memory p = c.payload;
        address r = address(reactive);
        assembly {
            mstore(add(p, 36), r) // first argument word := reactive contract address (what the proxy injects)
        }
        vm.prank(proxyOf[c.chainId]);
        bytes memory ret;
        (ok, ret) = c.target.call{gas: c.gas}(p);
        if (!ok) {
            cbFailures++;
            lastRevertData = ret;
        }
        _collectLogs();
        _pullCallbacks();
    }

    function settle() internal {
        _collectLogs();
        _pullCallbacks();
        for (uint256 k; k < 200; ++k) {
            bool did;
            for (uint256 i; i < inbox.length; ++i) {
                if (!inboxDone[i]) {
                    deliverLog(i);
                    did = true;
                }
            }
            for (uint256 j; j < cbq.length; ++j) {
                if (!cbq[j].done) {
                    deliverCallback(j);
                    did = true;
                }
            }
            if (!did) break;
        }
    }

    /// @dev Advance `secs` and deliver a Cron10 tick (if subscribed), then settle.
    function tick(uint256 secs) internal returns (bool fired) {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
        fired = _queueCron();
        settle();
    }

    // ------------------------------------------------------------ fault injection

    /// @dev Collect fresh logs, then drop (never deliver to Lasna) every undelivered log with this topic0.
    function dropLogs(uint256 topic0) internal returns (uint256 n) {
        _collectLogs();
        _pullCallbacks();
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i] && inbox[i].topic0 == topic0) {
                inboxDone[i] = true;
                n++;
            }
        }
    }

    /// @dev Drop (never execute) every undelivered callback with this selector. Models a callback that never lands.
    function dropCallbacks(bytes4 sel) internal returns (uint256 n) {
        _collectLogs();
        _pullCallbacks();
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done && _selector(cbq[j].payload) == sel) {
                cbq[j].done = true;
                n++;
            }
        }
    }

    /// @dev Deliver only the next undelivered Cron10 log to Lasna (callbacks stay queued, not executed).
    function cronOnly(uint256 secs) internal returns (bool) {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
        if (!_queueCron()) return false;
        deliverLog(inbox.length - 1);
        return true;
    }

    // ----------------------------------------------------------------- queries

    function _selector(bytes memory payload) internal pure returns (bytes4 s) {
        assembly {
            s := mload(add(payload, 32))
        }
    }

    function _countCallbacks(bytes4 sel) internal view returns (uint256 n) {
        for (uint256 i; i < cbq.length; ++i) {
            if (_selector(cbq[i].payload) == sel) n++;
        }
    }

    function _subscribedTo(uint256 topic0) internal view returns (bool) {
        MockSystem sys = MockSystem(payable(SYS));
        for (uint256 i; i < sys.subsLength(); ++i) {
            if (sys.subAt(i).topic0 == topic0) return true;
        }
        return false;
    }
}
