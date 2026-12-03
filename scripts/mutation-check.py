#!/usr/bin/env python3
"""Mutation check: apply one small bug at a time to src/, run the test-suite, and report any mutant the suite fails to catch.

A surviving mutant means a bug of that shape could be introduced without a single test failing, so each survivor needs a
new test. Usage:  python3 scripts/mutation-check.py [--only SUBSTR] [--json out.json]
Sources are always restored, even on Ctrl-C.

Equivalent mutants deliberately NOT included (they change code but not observable behaviour, so no test can or should kill them):
  - dropping the early `|| o.refunded` return at the top of FillBondReactive._onOrderClosed: the rest of the handler is
    already a no-op for a refunded order (closeSeen is set, _tryRefund returns on `o.refunded`, stuck is guarded);
  - dropping the clamp `if (bondBack > r.bondLeft) bondBack = r.bondLeft;` in DestinationSettler.fill: provably unreachable
    (see MathTest.testFuzz_bond_returns_never_exceed_the_remaining_bond), kept as defence in depth;
  - the per-log `seen` dedupe that used to exist in react(): removed from the contract, because every handler is idempotent
    on its own key (fill bitmap, `exists`, `closeSeen`, receipts).
"""
import json, subprocess, sys, time, shutil, os

# Foundry installs to ~/.foundry/bin, which is often missing from non-interactive shells.
os.environ["PATH"] = os.path.expanduser("~/.foundry/bin") + os.pathsep + os.environ.get("PATH", "")

O, D, R = "src/OriginSettler.sol", "src/DestinationSettler.sol", "src/FillBondReactive.sol"

# (id, description, file, anchor, old, new). `old` is replaced once, searched from the first occurrence of `anchor`.
M = [
 # ---- OriginSettler: access control, idempotency, accounting guards
 ("O01", "release: drop onlyServiceProvider", O, "function release(", "        onlyServiceProvider\n", ""),
 ("O02", "release: drop onlyCallbackSender", O, "function release(", "        onlyCallbackSender(reactive_)\n", ""),
 ("O03", "refund: drop onlyServiceProvider", O, "function refund(", "        onlyServiceProvider\n", ""),
 ("O04", "refund: drop onlyCallbackSender", O, "function refund(", "        onlyCallbackSender(reactive_)\n", ""),
 ("O05", "release: drop over-release guard", O, "function release(", "if (used + amount > dep) revert OverRelease(amount, dep - used);", ""),
 ("O06", "refund: drop over-release guard", O, "function refund(", "if (used + amount > dep) revert OverRelease(amount, dep - used);", ""),
 ("O07", "release: drop idempotency on fillKey", O, "function release(", "if (paid[fillKey]) {", "if (false) {"),
 ("O08", "refund: drop once-per-order", O, "function refund(", "if (closedOut[orderId]) {", "if (false) {"),
 ("O09", "open: window check weakened", O, "function open(", "o.fillDeadline <= block.timestamp + MIN_WINDOW", "o.fillDeadline < block.timestamp"),
 ("O10", "open: drop user == msg.sender", O, "function open(", "o.user != msg.sender || ", ""),
 ("O11", "refund: pays half", O, "function refund(", "safeTransfer(o.user, amount)", "safeTransfer(o.user, amount / 2)"),
 ("O12", "reannounce: drop owner check", O, "function reannounce(", "o.user != msg.sender || ", ""),
 ("O13", "reannounce: drop cooldown", O, "function reannounce(", "if (last != 0 && block.timestamp < uint256(last) + REANNOUNCE_COOLDOWN) revert TooSoon();", ""),
 ("O14", "release: duplicate emits no receipt", O, "function release(", "            emit Released(orderId, fillKey, solverRepay, amount);\n            return;", "            return;"),
 ("O15", "refund: duplicate emits no receipt", O, "function refund(", "            emit Refunded(orderId, orders[orderId].user, refunded[orderId]); // receipt again; no state change\n            return;", "            return;"),
 ("O16", "release: transfers to msg.sender", O, "function release(", "safeTransfer(solverRepay, amount)", "safeTransfer(msg.sender, amount)"),
 # ---- DestinationSettler
 ("D01", "register: drop onlyServiceProvider", D, "function register(", "external onlyServiceProvider onlyCallbackSender(reactive_)", "external onlyCallbackSender(reactive_)"),
 ("D02", "register: drop onlyCallbackSender", D, "function register(", "external onlyServiceProvider onlyCallbackSender(reactive_)", "external onlyServiceProvider"),
 ("D03", "close: drop onlyServiceProvider", D, "function close(", "        onlyServiceProvider\n", ""),
 ("D04", "close: drop onlyCallbackSender", D, "function close(", "        onlyCallbackSender(reactive_)\n", ""),
 ("D05", "replayFills: drop onlyServiceProvider", D, "function replayFills(", "        onlyServiceProvider\n", ""),
 ("D06", "replayFills: drop onlyCallbackSender", D, "function replayFills(", "        onlyCallbackSender(reactive_)\n", ""),
 ("D07", "bond is 1% not 10%", D, "", "BOND_BPS = 1000", "BOND_BPS = 100"),
 ("D08", "reservation window 3000 s", D, "", "RESERVATION_WINDOW = 30", "RESERVATION_WINDOW = 3000"),
 ("D09", "reserve: deadline >= instead of >", D, "function reserve(", "block.timestamp > s.fillDeadline", "block.timestamp >= s.fillDeadline"),
 ("D10", "fill: deadline >= instead of >", D, "function fill(", "block.timestamp > s.fillDeadline", "block.timestamp >= s.fillDeadline"),
 ("D11", "fill: reservation expiry >= instead of >", D, "function fill(", "block.timestamp > r.expiry", "block.timestamp >= r.expiry"),
 ("D12", "close: early check < instead of <=", D, "function close(", "if (block.timestamp <= dl) return;", "if (block.timestamp < dl) return;"),
 ("D13", "sweep: expiry >= instead of >", D, "function _sweepExpired(", "r.active && block.timestamp > r.expiry", "r.active && block.timestamp >= r.expiry"),
 ("D14", "reserve: drop expiry cap by fillDeadline", D, "function reserve(", "if (expiry > s.fillDeadline) expiry = s.fillDeadline;", ""),
 ("D15", "reserve: drop overbooking check", D, "function reserve(", "if (amount > capacity) revert Overbooked();", ""),
 ("D16", "fill: drop overfill check", D, "function fill(", "if (r.filled + amount > r.amount) revert Overfill();", ""),
 ("D17", "fill: last fill does not return bond", D, "function fill(", "bondBack = r.bondLeft; // exact: last fill returns the remainder", "bondBack = 0;"),
 ("D18", "fill: no pro-rata bond return", D, "function fill(", "bondBack = (r.bond * amount) / r.amount;", "bondBack = 0;"),
 ("D19", "sweep: slashes half the bond", D, "function _sweepExpired(", "uint256 slash = r.bondLeft;", "uint256 slash = r.bondLeft / 2;"),
 ("D20", "sweep: slash goes to the solver", D, "function _sweepExpired(", "safeTransfer(s.recipient, slash)", "safeTransfer(solver, slash)"),
 ("D21", "fill: output goes to the solver, not the recipient", D, "function fill(", "token.safeTransferFrom(msg.sender, s.recipient, amount);", "token.safeTransferFrom(msg.sender, msg.sender, amount);"),
 ("D22", "fill: fillSeq not incremented", D, "function fill(", "uint256 seq = ++s.fillCount;", "uint256 seq = s.fillCount;"),
 ("D23", "register: not idempotent", D, "function register(", "if (s.registered || s.closed) return;", "if (s.closed) return;"),
 ("D24", "close: no re-announce when closed", D, "function close(", "            emit OrderClosed(orderId, s.filledTotal, s.fillCount, s.slashedTotal);\n            return;\n        }\n        uint32 dl", "            return;\n        }\n        uint32 dl"),
 ("D25", "replayFills: no batch cap", D, "function replayFills(", "if (maxCount > MAX_REPLAY) maxCount = MAX_REPLAY;", ""),
 ("D26", "replayFills: no end clamp", D, "function replayFills(", "if (end > count + 1) end = count + 1;", ""),
 ("D27", "reserve: no solver cap", D, "function reserve(", "if (_solvers[orderId].length >= MAX_SOLVERS) revert TooManySolvers();", ""),
 ("D28", "reserve: allowed after close", D, "function reserve(", "if (s.closed) revert OrderClosedAlready();", ""),
 ("D29", "fill: allowed after close", D, "function fill(", "if (s.closed) revert OrderClosedAlready();", ""),
 ("D30", "sweep: slashes inactive reservations too", D, "function _sweepExpired(", "if (r.active && block.timestamp > r.expiry) {", "if (block.timestamp > r.expiry) {"),
 ("D31", "close: blind close uses wrong deadline", D, "function close(", "uint32 dl = s.registered ? s.fillDeadline : fillDeadline;", "uint32 dl = s.fillDeadline;"),
 ("D32", "reserve: re-reserve while active allowed", D, "function reserve(", "if (r.active) revert ReservationActive();", ""),
 # ---- FillBondReactive
 ("R01", "no fill replay", R, "", "if (o.stuck) _maybeReplay(orderId, o);", "// mutated"),
 ("R02", "no ack retry", R, "function _onCron(", "        _retryUnackedPass();\n", ""),
 ("R03", "no seq dedupe", R, "function _onFill(", "if (isSeen(orderId, seq)) return;", ""),
 ("R05", "refund = full input", R, "function _tryRefund(", "o.paidIn >= o.inAmt ? 0 : o.inAmt - o.paidIn", "o.inAmt"),
 ("R06", "refund does not wait for all fills", R, "function _tryRefund(", " || o.fillsSeen < p.fillCount", ""),
 ("R07", "stuck not counted", R, "function _onOrderClosed(", "stuckOrders += 1;", ""),
 ("R08", "awaitingClose never decremented", R, "function _onOrderClosed(", "awaitingClose -= 1;", ""),
 ("R09", "urgent window never reached", R, "function _refreshUrgent(", "block.timestamp + NEAR >= o.deadline", "block.timestamp + NEAR >= o.deadline + 100000"),
 ("R10", "scan does not jump words", R, "function _firstMissing(", "s += width;", "s += 1;"),
 ("R11", "ack keyed on wrong topic", R, "function react(", "_ack(bytes32(log.topic2)); // topic2 = fillKey", "_ack(bytes32(log.topic1));"),
 ("R12", "close ignores grace", R, "function _closeAndReplayPass(", "block.timestamp <= uint256(o.deadline) + CLOSE_GRACE", "block.timestamp <= uint256(o.deadline)"),
 ("R13", "close retry not rate limited", R, "function _closeAndReplayPass(", "if (o.lastCloseAt != 0 && block.timestamp < uint256(o.lastCloseAt) + closeWait) continue;", ""),
 ("R14", "init: anyone can init", R, "function init(", "if (msg.sender != owner) revert NotOwner();", ""),
 ("R15", "origin logs not checked against the settler address", R, "function react(", "if (log.chainId == originChainId && log.contractAddress == originSettler) {", "if (log.chainId == originChainId) {"),
 ("R16", "dest logs not checked against the settler address", R, "function react(", "} else if (log.chainId == destChainId && log.contractAddress == destSettler) {", "} else if (log.chainId == destChainId) {"),
 ("R17", "duplicate OrderOpened re-registers", R, "function _onOrderOpened(", "if (orders[orderId].exists) return;", ""),
 ("R18", "replay always from seq 1", R, "function _maybeReplay(", "uint64 from = _firstMissing(orderId, o);", "uint64 from = 1;"),
 ("R20", "cron stays on after idle", R, "function _syncCron(", "if (awaitingClose + stuckOrders + _unacked.length > 0) want = urgent ? MODE_FAST : MODE_SLOW;", "want = urgent ? MODE_FAST : MODE_SLOW;"),
 # ---- fixes from the final audit: each mutant re-introduces the bug, so the regression tests must fail
 ("D33", "fill: accepts a zero repay address (B1)", D, "function fill(", "if (repayOnOrigin == address(0)) revert ZeroRepay();", ""),
 ("D34", "reserve: no minimum reservation (B3)", D, "function reserve(", "if (amount < (s.outputAmount * MIN_RESERVATION_BPS) / 10_000 && amount != capacity) revert ReservationTooSmall();", ""),
 ("D35", "reserve: minimum has no remainder exception", D, "function reserve(", " && amount != capacity", ""),
 ("D36", "reserve: zero bond allowed (B3)", D, "function reserve(", "if (bond == 0) revert ZeroBond();", ""),
 ("D37", "sweep: settled slots are never freed (B3)", D, "function _sweepExpired(", "            if (!r.active) {\n                list[i]", "            if (false) {\n                list[i]"),
 ("D38", "sweep: freed solver stays marked as present", D, "function _sweepExpired(", "                _isSolver[orderId][solver] = false;\n", ""),
 ("R21", "close retries are never capped (B2)", R, "function _closeAndReplayPass(", "if (o.closeAttempts >= MAX_CLOSE_ATTEMPTS) {", "if (false) {"),
 ("R22", "replay requests are never capped (B2)", R, "function _maybeReplay(", "if (o.replayAttempts >= MAX_REPLAY_ATTEMPTS) {", "if (false) {"),
 ("R23", "ack retries are never capped (B2)", R, "function _retryUnackedPass(", "if (p.attempts >= MAX_ACK_ATTEMPTS) {", "if (false) {"),
 ("R24", "rearm: anyone can call", R, "function rearm(", "if (msg.sender != owner) revert NotOwner();", ""),
 ("R25", "rearmOrder: anyone can call", R, "function rearmOrder(", "if (msg.sender != owner) revert NotOwner();", ""),
 ("R26", "late OrderClosed double-decrements awaitingClose", R, "function _onOrderClosed(", "            if (closeAbandoned[orderId]) closeAbandoned[orderId] = false;\n            else awaitingClose -= 1;", "            awaitingClose -= 1;"),
 ("R27", "urgency counts abandoned orders", R, "function _refreshUrgent(", "!closeAbandoned[id] && ", ""),
 ("R28", "late receipt re-removes an abandoned entry", R, "function _ack(", "if (!p.abandoned) _removeUnacked(key);", "_removeUnacked(key);"),
 ("R29", "abandoned ack entries keep cron alive", R, "function _retryUnackedPass(", "            _removeUnacked(dead[i]);\n", ""),
 ("R30", "replay re-arms itself after abandonment", R, "function _onOrderClosed(", " && !replayAbandoned[orderId]", ""),
 ("R31", "rearmOrder keeps the old close attempts", R, "function rearmOrder(", "            o.closeAttempts = 0;\n", ""),
 ("R32", "close retry has no backoff", R, "function _closeAndReplayPass(", "(o.closeAttempts > 1 ? (o.closeAttempts < 7 ? o.closeAttempts - 1 : 6) : 0)", "0"),
 ("R33", "ack cap off by one", R, "function _retryUnackedPass(", "if (p.attempts >= MAX_ACK_ATTEMPTS) {", "if (p.attempts > MAX_ACK_ATTEMPTS) {"),
 ("R35", "cron tick does 10x the work (could exceed Lasna's 900k gas cap)", R, "", "MAX_CLOSES_PER_TICK = 5;", "MAX_CLOSES_PER_TICK = 50;"),
 ("R34", "rearm does not reset attempts", R, "function rearm(", "        p.attempts = 0;\n", ""),
 ("O17", "open: no amount cap (F1)", O, "function open(", "if (o.inputAmount > type(uint128).max || o.outputAmount > type(uint128).max) revert AmountTooLarge();", ""),
 ("O18", "open: input cap weakened to uint160 (F1)", O, "function open(", "o.inputAmount > type(uint128).max", "o.inputAmount > type(uint160).max"),
 ("O19", "open: output cap weakened to uint160 (F1)", O, "function open(", "o.outputAmount > type(uint128).max", "o.outputAmount > type(uint160).max"),
 ("O20", "reannounce cooldown is 0", O, "", "REANNOUNCE_COOLDOWN = 300;", "REANNOUNCE_COOLDOWN = 0;"),
 ("D39", "fill: no uint96 cap on a fill", D, "function fill(", "if (amount > type(uint96).max) revert AmountTooLarge();", ""),
 ("D40", "minimum reservation is 0.01% not 1%", D, "", "MIN_RESERVATION_BPS = 100;", "MIN_RESERVATION_BPS = 1;"),
 ("R36", "urgent window is 15 s not 150 s", R, "", "NEAR = 150;", "NEAR = 15;"),
 ("R37", "receipt wait is 150 s not 15 s", R, "", "ACK_WAIT = 15;", "ACK_WAIT = 150;"),
 ("R38", "replay scan spans one word per tick", R, "", "MAX_SCAN_WORDS = 8;", "MAX_SCAN_WORDS = 1;"),
 ("R40", "subscribes to Filled twice, never FillReplayed", R, "function init(", "_sub(destChainId, destSettler_, T_FILL_REPLAYED);", "_sub(destChainId, destSettler_, T_FILLED);"),
 ("R41", "subscribes to Released twice, never Refunded", R, "function init(", "_sub(originChainId, originSettler_, T_REFUNDED);", "_sub(originChainId, originSettler_, T_RELEASED);"),
 ("R42", "OrderClosed subscribed on the wrong chain", R, "function init(", "_sub(destChainId, destSettler_, T_ORDER_CLOSED);", "_sub(originChainId, destSettler_, T_ORDER_CLOSED);"),
]

def sh(*a, **k):
    return subprocess.run(a, capture_output=True, text=True, **k)

def main():
    only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else None
    ids = sys.argv[sys.argv.index("--ids") + 1].split(",") if "--ids" in sys.argv else None
    inv_only = "--invariants-only" in sys.argv  # judge mutants by the invariant suite alone (is it a real safety net?)
    out = sys.argv[sys.argv.index("--json") + 1] if "--json" in sys.argv else None
    files = {O, D, R}
    backup = {f: open(f).read() for f in files}
    results = []
    try:
        base = sh("forge", "test", "-q")
        if base.returncode != 0:
            print("baseline suite is failing; fix it before mutation testing"); print(base.stdout[-1500:]); sys.exit(2)
        for mid, desc, f, anchor, old, new in M:
            if only and only not in mid and only not in desc:
                continue
            if ids and mid not in ids:
                continue
            src = backup[f]
            start = src.index(anchor) if anchor else 0
            i = src.find(old, start)
            if i < 0:
                results.append((mid, desc, "STALE (pattern not found)")); print(f"{mid} STALE  {desc}"); continue
            open(f, "w").write(src[:i] + new + src[i + len(old):])
            t0 = time.time()
            if sh("forge", "build", "-q").returncode != 0:
                status = "INVALID (does not compile)"
            else:
                fast = sh("forge", "test", "-q", "--no-match-contract", "InvariantsTest") if not inv_only else None
                if fast is not None and fast.returncode != 0:
                    status = "killed"
                else:
                    inv = sh("forge", "test", "-q", "--match-contract", "InvariantsTest")
                    status = "killed (invariants)" if inv.returncode != 0 else "SURVIVED"
            open(f, "w").write(src)
            results.append((mid, desc, status))
            print(f"{mid} {status:28s} {desc}  [{time.time()-t0:.0f}s]", flush=True)
    finally:
        for f, s in backup.items():
            open(f, "w").write(s)
    surv = [r for r in results if r[2] == "SURVIVED" or r[2].startswith("STALE")]
    killed = sum(1 for r in results if r[2].startswith("killed"))
    print(f"\n{killed} killed, {len(surv)} survived/stale, {sum(1 for r in results if r[2].startswith('INVALID'))} invalid, of {len(results)}")
    for r in surv: print("  ->", r[0], r[1], r[2])
    if out: json.dump([{"id": a, "mutation": b, "result": c} for a, b, c in results], open(out, "w"), indent=2)
    sys.exit(1 if surv else 0)

if __name__ == "__main__":
    main()
