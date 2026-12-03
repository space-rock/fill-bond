# FillBond — Build Plan (handoff for Claude Code)

> Bonded, multi-solver settlement for cross-chain intents, run by Reactive Omni.
> A user escrows tokens on Base Sepolia. Solvers reserve slices of the order with a bond and deliver on Unichain Sepolia.
> Reactive (Lasna) pays each solver back on Base about a second after their fill.
> Solvers who reserve and don't deliver lose their bond to the user, and the unfilled remainder is refunded automatically.

- **Hackathon:** Reactive Omni Buildathon (DoraHacks). **Track: Every Second Counts.**
- **Hard deadline:** 6 Dec 2026, 01:30 IST (5 Dec 20:00 UTC). Submit as soon as everything works.
- **Judging (each scored 1–5):** Execution (reactive txs + callbacks on-chain, or the entry is not scored), Integration (Reactive does real work), Usefulness, Craft (readable code, demo, docs).
- **Submission needs:** public repo, deployed addresses, tx hashes covering every loop from origin event to callback, a demo video under 3 minutes, and **full-loop latency numbers**.
- **Positioning:** say "ERC-7683-inspired". Do not claim ERC-7683 compliance.

---

## 0. Verify before writing code (≈1 hour, do not skip)

The Reactive docs were checked on 2 Dec 2026. Omni changed some things from the legacy version, so confirm each item in `reactive-lib-omni` and one official Omni demo before relying on it:

1. **Library.** Install `reactive-lib-omni` (GitHub, Reactive-Network org) with `forge install`. The docs import it as `@reactive/src/base/AbstractReactive.sol`. Read `AbstractReactive`, `AbstractPayer`, `AbstractCallback`, `IReactive`, `ISystemContract`.
2. **react() guard.** Omni uses `onlySystem` (`SYSTEM = 0x8888888888888888888888888888888888888888`), not the legacy `vmOnly`.
3. **Callback event.** Get the exact `Callback(uint256 chain_id, address _contract, uint64 gas_limit, bytes payload)` signature that a reactive contract emits in Omni.
4. **Callback identity.** The proxy *overwrites the first 160 bits of the payload with the reactive contract's address*. So every callback function's first parameter is `address` (pass `address(0)` when encoding). Destination contracts inherit `AbstractCallback(callbackProxy_, callbackSender_)` and guard callback functions with **both** `onlyServiceProvider` and `onlyCallbackSender(reactive_)`.
5. **Dynamic subscriptions.** Check whether `react()` can call `subscribe`/`unsubscribe` in Omni, or whether the legacy split between the network instance and the ReactVM instance still applies. If `react()` can't subscribe, keep Cron10 subscribed permanently (see §4).
6. **Cron.** Subscribe with contract = legacy system address `0x0000000000000000000000000000000000fffFfF` and topic0:
   - Cron1 (~1 s): `0xf02d6ea5c22a71cffe930a4523fcb4f129be6c804db50e4202fb4e0b07ccb514`
   - Cron10 (~10 s): `0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687`
   - Every tick is billed, even if `react()` does nothing.
7. **Event ordering.** Confirm whether events from the same origin chain reach `react()` in block and log order. The design tolerates reordering (§4 "pending close"), but write down what you find.
8. **Funding.** Find out how to get lREACT on Lasna (faucet). Callbacks are billed to the **destination contract in that chain's native token** (Sepolia ETH on Base and Unichain). A contract in debt receives nothing. Expose a `coverDebt()` wrapper.

### Constants (testnet)

| Chain | Chain ID | Callback proxy |
|---|---|---|
| Base Sepolia | 84532 | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| Unichain Sepolia | 1301 | `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` |
| Reactive Lasna | 5318007 | `0x8888888888888888888888888888888888888888` |

Lasna RPC: `https://lasna-rpc.rnk.dev/`. Do not mix testnet and mainnet chains.

---

## 1. Scope

**In scope (MVP)**
- MockUSDC (6 decimals, open `mint`) on Base Sepolia and Unichain Sepolia.
- Open an order → mirror it to the destination → reserve with a bond → partial fills → per-fill repayment → close → slash → refund.
- 3 solvers in the demo, one of which deliberately fails.
- A latency harness with p50/p95 over ≥100 fills.
- A minimal read-only timeline page (stretch goal; CLI and scripts come first).

**Out of scope:** Permit2 and gasless orders, DEX routing, price auctions, solver reputation, mainnet, upgradeability.

---

## 2. Architecture

```
 Base Sepolia                     Reactive Lasna                    Unichain Sepolia
 ┌──────────────┐  OrderOpened   ┌─────────────────┐  register()   ┌───────────────────┐
 │OriginSettler │ ─────────────▶ │ FillBondReactive│ ────────────▶ │DestinationSettler │
 │ escrow       │                │ order book,     │               │ orders, bonds,    │
 │ release()  ◀─┼── callback ────│ fills, payouts, │ ◀── Filled ───│ reservations,     │
 │ refund()   ◀─┼── callback ────│ deadlines       │ ◀── Closed ───│ fills, slashing   │
 └──────────────┘                │                 │ ── close() ──▶│                   │
                                 └─────────────────┘   (Cron10)    └───────────────────┘
```

**Why reservations and bonds live on Unichain:** the destination chain can then enforce exclusivity, the overfill cap and fill deadlines with its own clock. This avoids a cross-chain race on fills, and the destination becomes the authority on how much was filled.

### The four Reactive loops (each must show tx hashes in the README)

| # | Origin event | Reactive does | Callback |
|---|---|---|---|
| L1 | `OrderOpened` on Base | stores the order | `register(...)` on Unichain → solvers can reserve |
| L2 | `Filled` on Unichain | dedupes, records the fill, computes the payout | `release(...)` on Base → solver repaid (**headline latency**) |
| L3 | Cron10 tick after `fillDeadline` | finds orders that are past due | `close(orderId)` on Unichain |
| L4 | `OrderClosed` on Unichain | reconciles the total fill, computes the refund | `refund(...)` on Base |

---

## 3. Contracts

### Shared types (`src/lib/Types.sol`)

```solidity
struct Order {               // ERC-7683-inspired (OnchainCrossChainOrder-like)
    address user;            // depositor on Base
    address inputToken;      // MockUSDC on Base
    uint256 inputAmount;     // escrowed, e.g. 1010e6
    address outputToken;     // MockUSDC on Unichain
    uint256 outputAmount;    // requested, e.g. 1000e6
    address recipient;       // receives output, compensation on Unichain
    uint32  fillDeadline;    // unix ts; fills accepted while block.timestamp <= fillDeadline
    uint256 nonce;
}
// orderId = keccak256(abi.encode(block.chainid, address(originSettler), order))
```

Payout rule, which must be deterministic and identical everywhere:
`payout(fillAmt) = fillAmt * inputAmount / outputAmount` (floor).
`refund = inputAmount - Σ payouts`, so rounding dust goes to the user.

### 3.1 `OriginSettler.sol` (Base Sepolia), inherits `AbstractCallback`

State: `orders[orderId]`, `deposited[orderId]`, `released[orderId]`, `refunded[orderId]`, `bool closedOut[orderId]`, `mapping(bytes32 fillKey => bool) paid`.

- `open(Order calldata o) returns (bytes32 orderId)`: pulls `inputAmount` with SafeERC20, requires `fillDeadline > block.timestamp + MIN_WINDOW`, then emits:
  - `OrderOpened(bytes32 indexed orderId, address indexed user, uint256 inputAmount, uint256 outputAmount, address recipient, address outputToken, uint32 fillDeadline)`. Keep it flat so Lasna can decode it cheaply.
- `release(address reactive_, bytes32 orderId, bytes32 fillKey, address solverRepay, uint256 amount)`: `onlyServiceProvider onlyCallbackSender(reactive_)`. Idempotent on `fillKey`. **Invariant: `released + refunded + amount <= deposited`.** Transfers to `solverRepay` and emits `Released(orderId, fillKey, solverRepay, amount)`.
- `refund(address reactive_, bytes32 orderId, uint256 amount)`: same guards. Callable once per order, same invariant. Pays `user` and emits `Refunded(orderId, user, amount)`.
- `coverDebt()` wrapper, plus `receive()` for ETH funding.

### 3.2 `DestinationSettler.sol` (Unichain Sepolia), inherits `AbstractCallback`

State per order: `{recipient, outputToken, outputAmount, fillDeadline, reservedTotal, filledTotal, fillCount, closed}`.
Per reservation `(orderId, solver)`: `{amount, filled, bond, expiry}`.
Params: `BOND_BPS = 1000` (10%), `RESERVATION_WINDOW = 30 s`.

- `register(address reactive_, bytes32 orderId, address recipient, address outputToken, uint256 outputAmount, uint32 fillDeadline)`: callback only, idempotent. Emits `OrderRegistered`.
- `reserve(bytes32 orderId, uint256 amount)`: the order must be registered and not closed. Call `_sweepExpired(orderId)` first. Require `reservedTotal + amount <= outputAmount`. Pull `bond = amount * BOND_BPS / 10000`. Set `expiry = min(now + RESERVATION_WINDOW, fillDeadline)`. Emit `Reserved(orderId, solver, amount, bond, expiry)`.
- `fill(bytes32 orderId, uint256 amount, address repayOnOrigin)`: the caller's reservation must exist with `now <= expiry`, `now <= fillDeadline` and `filled + amount <= reservation.amount`. Transfer `amount` from solver → `recipient`. Return the bond share for this fill. Increment `fillCount`. Emit:
  - `Filled(bytes32 indexed orderId, address indexed solver, uint256 amount, address repayOnOrigin, uint256 fillSeq)`
- `close(address reactive_, bytes32 orderId)`: callback only. **Must not revert when it's too early.** If `now <= fillDeadline` or the order is already closed, just return. Otherwise `_sweepExpired` (slash every unfilled remainder) and set `closed = true`. Emit `OrderClosed(bytes32 indexed orderId, uint256 filledTotal, uint256 fillCount, uint256 slashedTotal)`.
- `_sweepExpired(orderId)`: for each expired reservation with an unfilled remainder, transfer `slash = bond * (amount - filled) / amount` to `recipient` (compensation), release that capacity from `reservedTotal`, and emit `Slashed(orderId, solver, slash)`. Keep a small array of solvers per order (MVP: cap at 8 reservations per order).
- `coverDebt()`, `receive()`.

### 3.3 `FillBondReactive.sol` (Lasna), inherits `AbstractReactive`

Subscriptions (in the constructor): `OrderOpened` on OriginSettler (exact address), `Filled` and `OrderClosed` on DestinationSettler (exact address), and Cron10. **Never use wildcard contract addresses**, or anyone could forge events.

State:
```solidity
struct O { uint256 inAmt; uint256 outAmt; uint32 deadline; uint256 paidIn; uint256 fillsSeen; bool closeSeen; bool refunded; uint8 closeAttempts; }
mapping(bytes32 => O) orders;
mapping(bytes32 => bool) seen;   // key = keccak(chain_id, tx_hash, log_index)
bytes32[] open;                  // order ids awaiting close (swap-and-pop)
struct PendingClose { uint256 filledTotal; uint256 fillCount; }
mapping(bytes32 => PendingClose) pendingClose;
```

`react(LogRecord calldata log) external onlySystem`:
1. Dedupe on `(chain_id, tx_hash, log_index)`. Return if already seen.
2. **OrderOpened** → store the order, push to `open`, emit the `register` callback to Unichain.
3. **Filled** → `fillsSeen++`, `pay = payout(amount)`, `paidIn += pay`, `fillKey = keccak(tx_hash, log_index)`, emit the `release` callback to Base. Then, if `pendingClose` exists and `fillsSeen == fillCount`, run step 5.
4. **Cron10** → for each order in `open` with `block.timestamp > deadline + CLOSE_GRACE` (5 s) and `!closeSeen`: emit the `close` callback, `closeAttempts++`. Retry on later ticks until `OrderClosed` is seen. Bound the loop (max 10 orders per tick).
5. **OrderClosed** → `closeSeen = true`. If `fillsSeen < fillCount` (a fill event hasn't arrived yet), store it in `pendingClose` and wait. Otherwise the refund is `inAmt - paidIn`: emit the `refund` callback to Base and remove the order from `open`.

Callback gas limit: start at 500k and tune from the tests.

### 3.4 `MockUSDC.sol`
A 6-decimal ERC20 with an open `mint`, deployed on Base Sepolia and on Unichain Sepolia.

---

## 4. Safety rules (also README selling points)

- Every callback function uses `onlyServiceProvider` + `onlyCallbackSender(reactive)`.
- Base keeps its own books: `released + refunded <= deposited` for every order, and `release` is idempotent per `fillKey`. It never trusts Lasna's arithmetic alone.
- Unichain is the authority on fills (exclusivity, cap, deadline). Lasna refunds only after an authenticated `OrderClosed` **and** after it has seen as many fills as `fillCount`. Refunds are never inferred from a missing fill.
- `close()` doesn't revert when it's early, so a clock mismatch between Lasna and Unichain only causes a retry.
- All timers use `block.timestamp`. No block counts (Base makes 200 ms blocks).
- SafeERC20 and a reentrancy guard on every function that moves tokens.
- Cron cost: Cron10 rather than Cron1, because deadlines aren't latency-critical. Fill → release is event-driven. If dynamic subscribe works in Omni, subscribe to Cron10 only while `open.length > 0`.

---

## 5. Repo layout

```
fillbond/
├─ foundry.toml          # remappings: @reactive/=lib/reactive-lib-omni/, @openzeppelin/=...
├─ src/
│  ├─ lib/Types.sol
│  ├─ MockUSDC.sol
│  ├─ OriginSettler.sol
│  ├─ DestinationSettler.sol
│  └─ FillBondReactive.sol
├─ test/
│  ├─ Harness.sol        # local "Reactive": builds LogRecords from emitted logs, executes Callback payloads
│  ├─ Origin.t.sol
│  ├─ Destination.t.sol
│  ├─ Reactive.t.sol
│  ├─ EndToEnd.t.sol     # the 3-solver scenario, entirely local
│  └─ Invariants.t.sol
├─ script/
│  ├─ Deploy.s.sol       # per-chain deploy (--sig per chain), writes deployments/<chain>.json
│  ├─ Fund.s.sol         # mint MockUSDC, fund callback contracts with ETH, Lasna contract with lREACT
│  └─ Scenario.s.sol     # open order, 3 solvers reserve, 2 fill, 1 fails
├─ bench/
│  └─ latency.ts         # viem; watch Filled (Unichain) & Released (Base); CSV + p50/p95/p99
├─ web/                  # stretch: one static page, order timeline across 3 chains
├─ deployments/
└─ README.md
```

---

## 6. Tests (local, before any deployment)

`Harness.sol` simulates Reactive: it records logs with `vm.recordLogs()`, converts them into `LogRecord`s for `FillBondReactive.react()` (pranked as `SYSTEM`), takes each emitted `Callback`, overwrites the first 32-byte arg with the reactive address, and calls the destination contract pranked as the proxy.

Required cases:
- Happy path, single solver, full fill → payout = input, refund = 0.
- **3-solver scenario:** order 1010 in / 1000 out. A reserves 400 and fills. B reserves 350 and fills. C reserves 250 and doesn't fill. Expected: A gets 404.00, B gets 353.50, C is slashed 25 (sent to the recipient on Unichain), the user is refunded 252.50 on Base, and the A and B bonds are returned.
- Overfill rejected. Fill by a non-reserver rejected. Fill after reservation expiry rejected. Fill after `fillDeadline` rejected.
- Duplicate `Filled` log delivered twice → paid once.
- `OrderClosed` delivered before the last `Filled` → refund waits, then is correct.
- Early `close()` → no-op, and the next Cron retry succeeds.
- Unauthorized caller on every callback function → reverts.
- Invariant fuzz (256 runs × 200 calls): on Base, `released + refunded <= deposited`. On Unichain, `filledTotal <= outputAmount`, and token balances stay exactly solvent.

---

## 7. Deploy order

1. MockUSDC on Base Sepolia and on Unichain Sepolia.
2. `OriginSettler` (Base): constructor args are the Base proxy and the reactive address. Use a **CREATE2 or precomputed address** for the reactive contract, or deploy the reactive contract first and pass its address in. Settle this chicken-and-egg problem before writing scripts, because `callbackSender_` is immutable.
3. `DestinationSettler` (Unichain): same pattern.
4. `FillBondReactive` (Lasna) with both settler addresses. Fund it with lREACT.
5. Fund both settlers with Sepolia ETH for callback billing. Check that neither is in debt.
6. Write every address to `deployments/*.json` and the README.

---

## 8. Latency benchmark (track requirement)

`bench/latency.ts` (viem, WebSocket or 100 ms polling on both chains):
- For each fill, record the wall-clock time the `Filled` receipt is seen on Unichain and the time the matching `Released` receipt is seen on Base (match by `fillKey`). Also record both block timestamps.
- Also measure L1 (`OrderOpened` → `OrderRegistered`).
- Run ≥100 fills. Write `bench/results.csv` and print p50/p95/p99/max.
- Unichain block timestamps are only accurate to the second, so report wall-clock deltas as the headline number.
- **Capital-efficiency line for the README:** use the *measured* p50 to compute the average solver capital tied up waiting for repayment at $100k/day, versus a 10-minute bridge baseline. Label it an illustrative steady-flow model.

---

## 9. README and video checklist

- One-paragraph pitch plus the problem: solver capital is tied up until repayment, and a solver can reserve and walk away without consequences.
- Architecture diagram and the 4 loops, **each with real tx hashes** (origin event → Lasna tx → callback tx) and Reactscan links.
- The 3-solver result table with on-chain links.
- Latency table (p50/p95/p99, n ≥ 100) plus the capital-efficiency line.
- Safety section (§4), with the test and invariant counts.
- Deployed addresses, how to reproduce (`forge test`, deploy scripts, `bench/latency.ts`), and known limitations.
- Video (< 3 min): problem (20 s) → live 3-solver run with block-explorer tabs (90 s) → latency numbers (30 s) → safety and invariants (20 s).
- Name check: "FillBond" has no collision with the existing entries (avoid Sentinel/Guard/Tripwire/Till).
