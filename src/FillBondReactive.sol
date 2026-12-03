// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {IOriginSettler, IDestinationSettler} from "./lib/Interfaces.sol";
import {Constants} from "./lib/Constants.sol";
import {OrderLib} from "./lib/Types.sol";

/// @title FillBondReactive (Reactive Lasna)
/// @notice Order book + payout/refund brain. Four loops:
///   L1 OrderOpened(Base)  -> register(Unichain)
///   L2 Filled(Unichain)   -> release(Base)          (headline latency)
///   L3 Cron10 past due    -> close(Unichain)
///   L4 OrderClosed(Uni)   -> refund(Base)
/// Plus self-healing, because a reactive contract that runs out of funds receives nothing and drops events:
///   - fills are deduped by (orderId, fillSeq), so a replayed fill can never pay twice
///   - a closed order that is missing fills asks Unichain to replay them (Cron10, exponential backoff)
///   - every release/refund callback is acknowledged by Base's own Released/Refunded event, else re-requested
/// Cron is billed on every tick, so it is adaptive: Cron100 (~110 s) while waiting, Cron10 (~11 s) only within NEAR
/// seconds of a deadline (or once overdue) so a due order is still closed within seconds.
/// @dev Subscriptions are to exact contract addresses only; a wildcard would let anyone forge events.
contract FillBondReactive is AbstractReactive {
    // keccak of the canonical event signatures (see Interfaces.sol).
    uint256 internal constant T_ORDER_OPENED =
        uint256(keccak256("OrderOpened(bytes32,address,uint256,uint256,address,address,uint32)"));
    uint256 internal constant T_RELEASED = uint256(keccak256("Released(bytes32,bytes32,address,uint256)"));
    uint256 internal constant T_REFUNDED = uint256(keccak256("Refunded(bytes32,address,uint256)"));
    uint256 internal constant T_FILLED = uint256(keccak256("Filled(bytes32,address,uint256,address,uint256)"));
    uint256 internal constant T_FILL_REPLAYED =
        uint256(keccak256("FillReplayed(bytes32,uint256,address,uint256)"));
    uint256 internal constant T_ORDER_CLOSED = uint256(keccak256("OrderClosed(bytes32,uint256,uint256,uint256)"));

    uint64 internal constant GAS_REGISTER = 500_000;
    uint64 internal constant GAS_RELEASE = 500_000;
    uint64 internal constant GAS_CLOSE = 800_000; // up to 8 slash transfers
    uint64 internal constant GAS_REFUND = 500_000;
    uint64 internal constant GAS_REPLAY = 700_000; // up to MAX_REPLAY re-emitted fills

    uint32 public constant CLOSE_GRACE = 5;
    uint32 public constant CLOSE_RETRY = 20; // first retry delay for close(); doubles per attempt up to x64
    uint32 public constant REPLAY_RETRY = 20; // base seconds between replay requests; doubles per attempt (max x128)
    uint32 public constant ACK_WAIT = 15; // base seconds to wait for Base's receipt; doubles per attempt (max x32)
    // Work items per cron tick, per queue. A reactive transaction is capped at 900k gas on Lasna and a tick that exceeds it
    // fails (and is still billed) without ever draining its backlog, so keep a worst-case tick (2 queues x this many
    // callback requests) far below the cap.
    uint256 public constant MAX_CLOSES_PER_TICK = 5;
    uint256 public constant MAX_REPLAY = 25; // fills requested per replay callback
    // Every retry loop gives up after this many attempts, so a permanent fault cannot keep cron billing forever.
    // An abandoned item can be resumed with rearm / rearmOrder once the cause is fixed.
    uint8 public constant MAX_ACK_ATTEMPTS = 24;
    uint8 public constant MAX_REPLAY_ATTEMPTS = 24;
    uint8 public constant MAX_CLOSE_ATTEMPTS = 24;
    uint256 internal constant MAX_SCAN_WORDS = 8; // 256-fill words scanned per replay request
    uint256 public constant NEAR = 150; // seconds before a deadline at which cron switches from Cron100 to Cron10
    uint8 internal constant MODE_OFF = 0;
    uint8 internal constant MODE_SLOW = 1; // Cron100
    uint8 internal constant MODE_FAST = 2; // Cron10

    struct O {
        uint256 inAmt;
        uint256 outAmt;
        uint256 paidIn;
        uint256 fillsSeen; // distinct fill sequence numbers seen
        uint64 scanFrom; // every seq below this has been seen
        uint32 deadline;
        uint32 lastCloseAt;
        uint32 lastReplayAt;
        uint8 closeAttempts;
        uint8 replayAttempts;
        bool exists;
        bool closeSeen;
        bool refunded;
        bool stuck; // closed on Unichain, but some Filled event never reached us
    }

    struct PendingClose {
        uint256 filledTotal;
        uint256 fillCount;
        bool set;
    }

    /// @dev A release/refund callback that Base has not acknowledged yet.
    struct Pend {
        bytes32 orderId;
        address repay;
        uint32 sentAt;
        uint8 attempts;
        bool isRefund;
        bool active;
        bool abandoned; // gave up retrying; kept so a late receipt still clears it and the owner can rearm it
        uint256 amount;
    }

    address public immutable owner;
    uint256 public immutable originChainId;
    uint256 public immutable destChainId;

    address public originSettler;
    address public destSettler;
    bool public inited;
    uint8 public cronMode; // MODE_OFF / MODE_SLOW (Cron100) / MODE_FAST (Cron10)
    bool internal urgent; // an order still awaiting close is within NEAR seconds of its deadline (or overdue)
    uint256 public awaitingClose; // orders whose OrderClosed has not been seen
    uint256 public stuckOrders; // closed orders still missing fills
    // Cron runs only while awaitingClose + stuckOrders + unacked > 0 (it is billed on every tick).

    mapping(bytes32 => O) public orders;
    mapping(bytes32 => PendingClose) public pendingClose;
    mapping(bytes32 => mapping(uint256 => uint256)) internal _seenWords; // orderId => seq/256 => bitmap: the real payout dedupe
    bytes32[] internal _open; // order ids awaiting close/refund
    mapping(bytes32 => uint256) internal _openIdx; // index + 1
    uint256 internal _cursor;

    mapping(bytes32 => Pend) public pending; // fillKey, or refundKey(orderId)
    bytes32[] internal _unacked;
    mapping(bytes32 => uint256) internal _unackedIdx; // index + 1
    uint256 internal _ackCursor;

    mapping(bytes32 => bool) public closeAbandoned; // orderId => close() requests exhausted
    mapping(bytes32 => bool) public replayAbandoned; // orderId => replay requests exhausted

    error NotOwner();
    error AlreadyInited();
    error NotAbandoned();

    event Subscribed(address originSettler, address destSettler);
    event CloseRequested(bytes32 indexed orderId, uint8 attempt);
    event ReplayRequested(bytes32 indexed orderId, uint256 fromSeq, uint8 attempt);
    event CallbackRetried(bytes32 indexed key, uint8 attempt);
    event CronModeChanged(uint8 mode);
    event CallbackAbandoned(bytes32 indexed key);
    event ReplayAbandoned(bytes32 indexed orderId);
    event CloseAbandoned(bytes32 indexed orderId);
    event Rearmed(bytes32 indexed id);

    constructor(uint256 originChainId_, uint256 destChainId_) payable {
        owner = msg.sender;
        originChainId = originChainId_;
        destChainId = destChainId_;
    }

    /// @notice One-shot wiring (breaks the deploy chicken-and-egg: settlers need this contract's address first).
    function init(address originSettler_, address destSettler_) external {
        if (msg.sender != owner) revert NotOwner();
        if (inited) revert AlreadyInited();
        inited = true;
        originSettler = originSettler_;
        destSettler = destSettler_;

        _sub(originChainId, originSettler_, T_ORDER_OPENED);
        _sub(originChainId, originSettler_, T_RELEASED); // receipts for release()
        _sub(originChainId, originSettler_, T_REFUNDED); // receipts for refund()
        _sub(destChainId, destSettler_, T_FILLED);
        _sub(destChainId, destSettler_, T_FILL_REPLAYED);
        _sub(destChainId, destSettler_, T_ORDER_CLOSED);
        emit Subscribed(originSettler_, destSettler_);
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log) external onlySystem {
        if (
            (log.topic0 == Constants.CRON10_TOPIC || log.topic0 == Constants.CRON100_TOPIC)
                && log.contractAddress == Constants.CRON_SOURCE
        ) {
            _onCron();
            _refreshUrgent();
            _syncCron();
            return;
        }

        if (log.chainId == originChainId && log.contractAddress == originSettler) {
            if (log.topic0 == T_ORDER_OPENED) {
                _onOrderOpened(log);
            } else if (log.topic0 == T_RELEASED) {
                _ack(bytes32(log.topic2)); // topic2 = fillKey
            } else if (log.topic0 == T_REFUNDED) {
                _ack(_refundKey(bytes32(log.topic1)));
            }
        } else if (log.chainId == destChainId && log.contractAddress == destSettler) {
            if (log.topic0 == T_FILLED || log.topic0 == T_FILL_REPLAYED) {
                _onFill(log);
            } else if (log.topic0 == T_ORDER_CLOSED) {
                _onOrderClosed(log);
            }
        }
        // anything else falls through: reverting as a filter would still bill gas
        _syncCron();
    }

    // ---------------------------------------------------------------------- L1

    function _onOrderOpened(LogRecord calldata log) internal {
        bytes32 orderId = bytes32(log.topic1);
        if (orders[orderId].exists) return;

        (uint256 inAmt, uint256 outAmt, address recipient, address outToken, uint32 deadline) =
            abi.decode(log.data, (uint256, uint256, address, address, uint32));

        O storage o = orders[orderId];
        o.inAmt = inAmt;
        o.outAmt = outAmt;
        o.deadline = deadline;
        o.scanFrom = 1;
        o.exists = true;
        _open.push(orderId);
        _openIdx[orderId] = _open.length;
        awaitingClose += 1;
        _refreshUrgent();

        _callback(
            destChainId,
            destSettler,
            GAS_REGISTER,
            abi.encodeCall(IDestinationSettler.register, (address(0), orderId, recipient, outToken, outAmt, deadline))
        );
    }

    // ---------------------------------------------------------------------- L2

    /// @dev Handles both Filled and FillReplayed (identical data layout). Idempotent per (orderId, fillSeq), so any
    ///      mix of originals, replays and duplicate logs pays each fill exactly once.
    function _onFill(LogRecord calldata log) internal {
        bytes32 orderId = bytes32(log.topic1);
        O storage o = orders[orderId];
        if (!o.exists || o.refunded) return; // unknown order: Unichain's replay will bring the fill back later

        (uint256 amount, address repay, uint256 seq) = abi.decode(log.data, (uint256, address, uint256));
        if (isSeen(orderId, seq)) return;
        _seenWords[orderId][seq >> 8] |= (uint256(1) << (seq & 255));

        uint256 pay = OrderLib.payout(amount, o.inAmt, o.outAmt);
        o.fillsSeen += 1;
        o.paidIn += pay;

        // Same key for the original and any replay, so Base's paid[fillKey] blocks a double payment.
        bytes32 fillKey = keccak256(abi.encode(orderId, seq));
        _requestRelease(orderId, fillKey, repay, pay);

        if (pendingClose[orderId].set) _tryRefund(orderId);
    }

    // ---------------------------------------------------------------------- L3

    function _onCron() internal {
        _closeAndReplayPass();
        _retryUnackedPass();
    }

    /// @dev Walk open orders: ask for close() until OrderClosed arrives, then ask for fill replays while stuck.
    function _closeAndReplayPass() internal {
        uint256 n = _open.length;
        if (n == 0) return;
        uint256 budget = n < MAX_CLOSES_PER_TICK ? n : MAX_CLOSES_PER_TICK;
        uint256 c = _cursor % n;
        for (uint256 k; k < budget; ++k) {
            bytes32 orderId = _open[(c + k) % n];
            O storage o = orders[orderId];

            if (o.closeSeen) {
                if (o.stuck) _maybeReplay(orderId, o);
                continue;
            }
            if (closeAbandoned[orderId]) continue;
            if (block.timestamp <= uint256(o.deadline) + CLOSE_GRACE) continue;
            // 20 s, 40 s, 80 s ... capped at 1280 s between attempts
            uint256 closeWait = uint256(CLOSE_RETRY) << (o.closeAttempts > 1 ? (o.closeAttempts < 7 ? o.closeAttempts - 1 : 6) : 0);
            if (o.lastCloseAt != 0 && block.timestamp < uint256(o.lastCloseAt) + closeWait) continue;
            if (o.closeAttempts >= MAX_CLOSE_ATTEMPTS) {
                closeAbandoned[orderId] = true;
                awaitingClose -= 1;
                emit CloseAbandoned(orderId);
                continue;
            }

            o.lastCloseAt = uint32(block.timestamp);
            if (o.closeAttempts < type(uint8).max) o.closeAttempts += 1;
            emit CloseRequested(orderId, o.closeAttempts);
            _callback(
                destChainId,
                destSettler,
                GAS_CLOSE,
                abi.encodeCall(IDestinationSettler.close, (address(0), orderId, o.deadline))
            );
        }
        _cursor = c + budget;
    }

    function _maybeReplay(bytes32 orderId, O storage o) internal {
        uint256 wait = uint256(REPLAY_RETRY) << (o.replayAttempts < 7 ? o.replayAttempts : 7);
        if (o.lastReplayAt != 0 && block.timestamp < uint256(o.lastReplayAt) + wait) return;
        if (o.replayAttempts >= MAX_REPLAY_ATTEMPTS) {
            o.stuck = false;
            replayAbandoned[orderId] = true;
            stuckOrders -= 1;
            emit ReplayAbandoned(orderId);
            return;
        }

        uint64 from = _firstMissing(orderId, o);
        if (from == 0) return; // nothing missing after all; the next Filled/Replayed log will resolve the refund
        o.lastReplayAt = uint32(block.timestamp);
        if (o.replayAttempts < type(uint8).max) o.replayAttempts += 1;
        emit ReplayRequested(orderId, from, o.replayAttempts);
        _callback(
            destChainId,
            destSettler,
            GAS_REPLAY,
            abi.encodeCall(IDestinationSettler.replayFills, (address(0), orderId, from, MAX_REPLAY))
        );
    }

    /// @dev Lowest fillSeq in [1, fillCount] we have not seen, or 0 if none found yet. Scans the seen-bitmap a 256-fill
    ///      word at a time (at most MAX_SCAN_WORDS per call) and remembers how far it got, so a long run of already-seen
    ///      fills never causes a replay request for fills we already have.
    function _firstMissing(bytes32 orderId, O storage o) internal returns (uint64) {
        uint256 fillCount = pendingClose[orderId].fillCount;
        uint256 s = o.scanFrom;
        for (uint256 w; w < MAX_SCAN_WORDS && s <= fillCount; ++w) {
            uint256 bit = s & 255;
            uint256 word = _seenWords[orderId][s >> 8];
            uint256 width = 256 - bit; // seqs left in this word
            uint256 unseen = ~(word >> bit);
            if (width < 256) unseen &= (uint256(1) << width) - 1;
            if (unseen != 0) {
                uint256 k;
                while ((unseen >> k) & 1 == 0) ++k;
                s += k;
                o.scanFrom = uint64(s);
                return s <= fillCount ? uint64(s) : 0;
            }
            s += width; // whole rest of the word is seen: jump to the next word boundary
        }
        o.scanFrom = uint64(s);
        return 0;
    }

    /// @dev Re-request release/refund callbacks that Base never acknowledged. Base is idempotent, so this is safe.
    function _retryUnackedPass() internal {
        uint256 n = _unacked.length;
        if (n == 0) return;
        uint256 budget = n < MAX_CLOSES_PER_TICK ? n : MAX_CLOSES_PER_TICK;
        uint256 c = _ackCursor % n;
        bytes32[] memory dead = new bytes32[](budget);
        uint256 nd;
        for (uint256 k; k < budget; ++k) {
            bytes32 key = _unacked[(c + k) % n];
            Pend storage p = pending[key];
            uint256 wait = uint256(ACK_WAIT) << (p.attempts < 5 ? p.attempts : 5);
            if (block.timestamp < uint256(p.sentAt) + wait) continue;
            if (p.attempts >= MAX_ACK_ATTEMPTS) {
                dead[nd++] = key; // removed after the loop: it reshuffles _unacked
                continue;
            }

            p.sentAt = uint32(block.timestamp);
            if (p.attempts < type(uint8).max) p.attempts += 1;
            emit CallbackRetried(key, p.attempts);
            _sendPending(key, p);
        }
        for (uint256 i; i < nd; ++i) {
            _removeUnacked(dead[i]);
            pending[dead[i]].abandoned = true;
            emit CallbackAbandoned(dead[i]);
        }
        _ackCursor = c + budget;
    }

    // ---------------------------------------------------------------------- L4

    function _onOrderClosed(LogRecord calldata log) internal {
        bytes32 orderId = bytes32(log.topic1);
        O storage o = orders[orderId];
        if (!o.exists || o.refunded) return;

        (uint256 filledTotal, uint256 fillCount,) = abi.decode(log.data, (uint256, uint256, uint256));
        if (!o.closeSeen) {
            o.closeSeen = true;
            if (closeAbandoned[orderId]) closeAbandoned[orderId] = false;
            else awaitingClose -= 1;
            _refreshUrgent();
        }
        pendingClose[orderId] = PendingClose({filledTotal: filledTotal, fillCount: fillCount, set: true});
        _tryRefund(orderId); // waits if some fill has not reached us yet

        if (!o.refunded && !o.stuck && !replayAbandoned[orderId]) {
            o.stuck = true; // Cron10 now asks Unichain to replay the missing fills
            stuckOrders += 1;
        }
    }

    /// @dev Refund only after an authenticated OrderClosed AND as many distinct fills seen as the destination counted.
    function _tryRefund(bytes32 orderId) internal {
        O storage o = orders[orderId];
        PendingClose storage p = pendingClose[orderId];
        if (!p.set || o.refunded || o.fillsSeen < p.fillCount) return;

        o.refunded = true;
        if (o.stuck) {
            o.stuck = false;
            stuckOrders -= 1;
        }
        uint256 refundAmt = o.paidIn >= o.inAmt ? 0 : o.inAmt - o.paidIn;
        _requestRefund(orderId, refundAmt);
        _removeOpen(orderId);
    }

    // ------------------------------------------------------- Lasna -> Base callbacks

    function _requestRelease(bytes32 orderId, bytes32 fillKey, address repay, uint256 amount) internal {
        _track(fillKey, Pend(orderId, repay, uint32(block.timestamp), 0, false, true, false, amount));
        _callback(
            originChainId,
            originSettler,
            GAS_RELEASE,
            abi.encodeCall(IOriginSettler.release, (address(0), orderId, fillKey, repay, amount))
        );
    }

    function _requestRefund(bytes32 orderId, uint256 amount) internal {
        _track(_refundKey(orderId), Pend(orderId, address(0), uint32(block.timestamp), 0, true, true, false, amount));
        _callback(
            originChainId,
            originSettler,
            GAS_REFUND,
            abi.encodeCall(IOriginSettler.refund, (address(0), orderId, amount))
        );
    }

    function _sendPending(bytes32 key, Pend storage p) internal {
        if (p.isRefund) {
            _callback(
                originChainId,
                originSettler,
                GAS_REFUND,
                abi.encodeCall(IOriginSettler.refund, (address(0), p.orderId, p.amount))
            );
        } else {
            _callback(
                originChainId,
                originSettler,
                GAS_RELEASE,
                abi.encodeCall(IOriginSettler.release, (address(0), p.orderId, key, p.repay, p.amount))
            );
        }
    }

    function _refundKey(bytes32 orderId) internal pure returns (bytes32) {
        return keccak256(abi.encode("refund", orderId));
    }

    function _track(bytes32 key, Pend memory p) internal {
        if (pending[key].active) return;
        pending[key] = p;
        _unacked.push(key);
        _unackedIdx[key] = _unacked.length;
    }

    /// @dev Base emitted Released/Refunded for this key: the callback landed. Unknown keys are ignored. A late receipt
    ///      also clears an entry we had already given up on.
    function _ack(bytes32 key) internal {
        Pend storage p = pending[key];
        if (!p.active) return;
        if (!p.abandoned) _removeUnacked(key);
        delete pending[key];
    }

    function _removeUnacked(bytes32 key) internal {
        uint256 idx = _unackedIdx[key];
        uint256 last = _unacked.length;
        if (idx != last) {
            bytes32 moved = _unacked[last - 1];
            _unacked[idx - 1] = moved;
            _unackedIdx[moved] = idx;
        }
        _unacked.pop();
        delete _unackedIdx[key];
    }

    // ------------------------------------------------------------------- operator

    /// @notice Resume an abandoned release/refund retry after its cause (for example an unfunded settler) is fixed.
    function rearm(bytes32 key) external {
        if (msg.sender != owner) revert NotOwner();
        Pend storage p = pending[key];
        if (!p.active || !p.abandoned) revert NotAbandoned();
        p.abandoned = false;
        p.attempts = 0;
        p.sentAt = uint32(block.timestamp);
        _unacked.push(key);
        _unackedIdx[key] = _unacked.length;
        emit Rearmed(key);
        _syncCron();
    }

    /// @notice Resume an abandoned close or replay loop for an order.
    function rearmOrder(bytes32 orderId) external {
        if (msg.sender != owner) revert NotOwner();
        O storage o = orders[orderId];
        bool did;
        if (closeAbandoned[orderId]) {
            closeAbandoned[orderId] = false;
            o.closeAttempts = 0;
            o.lastCloseAt = 0;
            awaitingClose += 1;
            did = true;
        }
        if (replayAbandoned[orderId]) {
            replayAbandoned[orderId] = false;
            o.replayAttempts = 0;
            o.lastReplayAt = 0;
            if (!o.stuck && !o.refunded) {
                o.stuck = true;
                stuckOrders += 1;
            }
            did = true;
        }
        if (!did) revert NotAbandoned();
        emit Rearmed(orderId);
        _refreshUrgent();
        _syncCron();
    }

    // ------------------------------------------------------------------ helpers

    function _removeOpen(bytes32 orderId) internal {
        uint256 idx = _openIdx[orderId];
        if (idx == 0) return;
        uint256 last = _open.length;
        if (idx != last) {
            bytes32 moved = _open[last - 1];
            _open[idx - 1] = moved;
            _openIdx[moved] = idx;
        }
        _open.pop();
        delete _openIdx[orderId];
    }

    /// @dev Cron is billed on every tick. Off when nothing is outstanding; Cron100 while waiting, retrying or replaying;
    ///      Cron10 only while an order awaiting close is within NEAR seconds of its deadline (or overdue).
    function _syncCron() internal {
        uint8 want = MODE_OFF;
        if (awaitingClose + stuckOrders + _unacked.length > 0) want = urgent ? MODE_FAST : MODE_SLOW;
        uint8 cur = cronMode;
        if (want == cur) return;
        if (cur != MODE_OFF) _cronSubscription(cur, false);
        cronMode = want;
        if (want != MODE_OFF) _cronSubscription(want, true);
        emit CronModeChanged(want);
    }

    function _cronSubscription(uint8 mode, bool on) internal {
        uint256 topic = mode == MODE_FAST ? Constants.CRON10_TOPIC : Constants.CRON100_TOPIC;
        if (on) {
            SYSTEM.subscribe(
                block.chainid, Constants.CRON_SOURCE, topic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        } else {
            SYSTEM.unsubscribe(
                block.chainid, Constants.CRON_SOURCE, topic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
    }

    /// @dev Recomputed only where it can change: when an order opens or closes, and on each cron tick (time passing).
    ///      With more orders than one tick can walk, stay fast: correctness over cost.
    function _refreshUrgent() internal {
        uint256 n = _open.length;
        bool u;
        if (n > MAX_CLOSES_PER_TICK) {
            u = awaitingClose > 0;
        } else {
            for (uint256 i; i < n; ++i) {
                bytes32 id = _open[i];
                O storage o = orders[id];
                if (!o.closeSeen && !closeAbandoned[id] && block.timestamp + NEAR >= o.deadline) {
                    u = true;
                    break;
                }
            }
        }
        urgent = u;
    }

    function _sub(uint256 chainId, address addr, uint256 topic0) internal {
        SYSTEM.subscribe(chainId, addr, topic0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _callback(uint256 chainId, address target, uint64 gas, bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId, recipient: target, gasLimit: gas, payload: payload
            })
        );
    }

    // -------------------------------------------------------------------- views

    function openCount() external view returns (uint256) {
        return _open.length;
    }

    function openAt(uint256 i) external view returns (bytes32) {
        return _open[i];
    }

    function cronOn() external view returns (bool) {
        return cronMode != MODE_OFF;
    }

    function isSeen(bytes32 orderId, uint256 seq) public view returns (bool) {
        return (_seenWords[orderId][seq >> 8] >> (seq & 255)) & 1 == 1;
    }

    function unackedCount() external view returns (uint256) {
        return _unacked.length;
    }

    /// @notice Settle reactive-side debt from this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }
}
