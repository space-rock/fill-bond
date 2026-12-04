<div align="center">

# FillBond

**Bonded, multi-solver settlement for cross-chain intents, run by Reactive Omni.**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Solidity](https://img.shields.io/badge/solidity-0.8.30-363636.svg)](foundry.toml)
[![Built with Foundry](https://img.shields.io/badge/built%20with-Foundry-orange.svg)](https://book.getfoundry.sh/)
[![Reactive Omni](https://img.shields.io/badge/Reactive-Omni-6c5ce7.svg)](https://reactive.network)

[Overview](#overview) · [How it works](#how-it-works) · [Live results](#live-results) · [Self-healing](#self-healing) · [Contracts](#contracts) · [Quick start](#quick-start)

</div>

---

## Overview

A user escrows tokens on **Base Sepolia**. Solvers reserve slices of the order with a bond and deliver on **Unichain Sepolia**. A reactive contract on **Reactive Lasna** repays each solver on Base a few seconds after their fill (**p50 2.35 s, p99 3.38 s over 100 live fills in one run**). A solver who reserves and doesn't deliver loses their bond to the order recipient, and the unfilled remainder is refunded automatically. If the reactive contract runs out of funds and drops events, or a callback never lands, it heals itself once the cause is fixed.

Built for the Reactive Omni Buildathon, track *Every Second Counts*. The design is ERC-7683-inspired; it is not ERC-7683 compliant.

| | |
|---|---|
| Fill → solver repaid, 100 fills | p50 **2.35 s**, p95 3.14 s, p99 3.38 s, max 8.20 s |
| Open order → registered on Unichain | 3.7 s, 4.4 s, 4.5 s |
| 3-solver scenario | all four reactive loops live: A +404.00, B +353.50, C slashed 25, user refunded 252.50 |
| Cost on Lasna | 0.051 lREACT per fill, all-in (237 reactions for a 100-fill order) |
| Recovery | reactive contract out of lREACT healed in 145 s; callbacks that never landed were retried until settled |
| Tests | 122 tests, including 10 invariants |

## The problem

1. Solver capital is tied up until the origin chain repays them. With a bridge-style wait that's minutes of idle capital per fill.
2. A solver can claim an order and walk away, and nobody pays for the time that wastes.

FillBond makes repayment event-driven (`Filled` on Unichain triggers payout on Base through a reactive contract) and makes reservation costly (a 10% bond, slashed to the order recipient for any unfilled remainder).

## Why Reactive Omni

Every step of the loop is an event on one chain that must become a transaction on another: a fill on Unichain pays a solver on Base, an expired deadline closes an order, a close refunds the user. Omni runs at about 1 s blocks with instant finality, so the reactive hop adds seconds rather than minutes, and the whole path from `Filled` to repayment is measured in single-digit seconds. Nothing in FillBond is polled by an off-chain bot: the reactive contract is the relayer, the scheduler and the retry loop.

## How it works

```
 Base Sepolia                     Reactive Lasna                    Unichain Sepolia
 ┌──────────────┐  OrderOpened   ┌─────────────────┐  register()   ┌───────────────────┐
 │OriginSettler │ ─────────────▶ │ FillBondReactive│ ────────────▶ │DestinationSettler │
 │ escrow       │                │ order book,     │               │ orders, bonds,    │
 │ release()  ◀─┼── callback ────│ fills, payouts, │ ◀── Filled ───│ reservations,     │
 │ refund()   ◀─┼── callback ────│ deadlines       │ ◀── Closed ───│ fills, slashing   │
 └──────────────┘                │                 │ ── close() ──▶│                   │
                                 └─────────────────┘ (Cron100/10)  └───────────────────┘
```

Reservations and bonds live on Unichain so that chain, with its own clock, enforces exclusivity, the overfill cap and fill deadlines. There is no cross-chain race on fills; Unichain is the authority on how much was filled.

### The four reactive loops

| # | Trigger | Reactive does | Callback |
|---|---|---|---|
| L1 | `OrderOpened` (Base) | stores the order | `register(...)` on Unichain |
| L2 | `Filled` (Unichain) | dedupes by `(orderId, fillSeq)`, computes payout | `release(...)` on Base, solver repaid (headline latency) |
| L3 | cron tick after `fillDeadline` | finds orders past due | `close(...)` on Unichain |
| L4 | `OrderClosed` (Unichain) | reconciles total fill, computes refund | `refund(...)` on Base |

Payout rule, identical everywhere: `payout(fill) = fill * inputAmount / outputAmount` (floor). `refund = inputAmount - Σ payouts`, so rounding dust goes to the user. Each fill has a stable key, `fillKey = keccak256(abi.encode(orderId, fillSeq))`, so a replayed fill can never be paid twice.

### Reactive Omni integration

- Callbacks use `SYSTEM.requestCallbackV_1_0(...)`; the legacy `Callback` event is deprecated.
- The proxy overwrites the first argument of every callback payload with the reactive contract's address, so every callback function takes an `address` first and is guarded by `onlyServiceProvider` **and** `onlyCallbackSender(reactive_)`.
- `react()` is guarded by `onlySystem`, and subscriptions are to exact contract addresses (six, no wildcards).
- `react()` subscribes and unsubscribes at runtime, which is how the adaptive cron works.
- The reactive contract is deployed first; settlers take its address as their immutable callback sender; a one-shot owner-only `init()` then subscribes to the exact settler addresses.
- A reactive transaction is capped at 900,000 gas on Lasna, so every reaction is gas-tested under half the cap and each cron tick does a bounded amount of work (at most 5 close/replay requests and 5 receipt retries).
- All timers use `block.timestamp`, never block counts (Base Sepolia produces blocks every 200 ms).

**Adaptive cron.** Cron is billed on every tick whether or not it does anything, so the reactive contract picks the cheapest tick that still closes orders promptly:

| Mode | Tick | Used when |
|---|---|---|
| off | none | nothing is awaiting close, stuck or unacknowledged |
| slow | Cron100 (~110 s) | waiting for a far deadline, or retrying / replaying |
| fast | Cron10 (~11 s) | an order awaiting close is within 150 s of its deadline, or overdue |

## Live results

### A real three-solver order

A user escrowed 1,010 MockUSDC on Base and asked for 1,000 on Unichain. Order `0x728a9f640aa591d5eab6924b373a3268dc0bc7626758d0ca2d7bb0d6be02b2e1`.

| Solver | Reserves | Does | Result |
|---|---|---|---|
| A | 400 (bond 40) | fills 400 | repaid 404.00 on Base, bond returned |
| B | 350 (bond 35) | fills 350 | repaid 353.50 on Base, bond returned |
| C | 250 (bond 25) | nothing | slashed 25, paid to the order recipient |
| User | | | refunded 252.50 on Base |

| Loop | Trigger | Lasna reaction | Callback |
|---|---|---|---|
| L1 register | [order opened on Base](https://sepolia.basescan.org/tx/0x31820763e107190e88c3bcd82eee95259af9a74cc6f0ff6f6c76fb105728b0c9) | [order received](https://lasna.reactscan.net/tx/0xa2e3d923995172b8cfb85280de5916d52699d0ba991dd10f0d3afbc1d2be5db1) | [registered on Unichain](https://sepolia.uniscan.xyz/tx/0xf2e43931271ac3ed07c7f13f1992459eb052fdc0818ef290b02a082870d8f6b9) |
| L2 repay A | [fill on Unichain](https://sepolia.uniscan.xyz/tx/0x7b3da7eb624ecf4a53bcfdbba68c4bcc694f31971eb17694d422536b29fe51e8) | [release requested](https://lasna.reactscan.net/tx/0x694e8575d86fe7f791261366d49137cae4ee12250ad6c702feabfd863eb1aa5a) | [solver repaid on Base](https://sepolia.basescan.org/tx/0xa92ab8ffca0cea975623d028ece0533f34ee4560313482b6e2ffdb230b7e332d) |
| L2 repay B | [fill on Unichain](https://sepolia.uniscan.xyz/tx/0xf64a90a6d1aa7742f604a0e127dd30c6defdce475cce8815b1af6fa54a056dcc) | [release requested](https://lasna.reactscan.net/tx/0xd87dc1a768a1002d74cc4bdc2d327330a109391c6b76bb7f876000cad04264b0) | [solver repaid on Base](https://sepolia.basescan.org/tx/0xde981739378511c98a807653f0b56d1132529d405275954f9ebe0aa581c5bd1b) |
| L3 close | cron tick after the deadline | [close requested](https://lasna.reactscan.net/tx/0x057cb034a6ef864eec6a335a73fec76e4eefd350f2ae63f029eda08446924738) | [closed and bond slashed on Unichain](https://sepolia.uniscan.xyz/tx/0x1615c9c1df88066cdcab7530f4918aafdbee3aa1b1f317c9763cb2bc91cc8d34) |
| L4 refund | [order closed on Unichain](https://sepolia.uniscan.xyz/tx/0x1615c9c1df88066cdcab7530f4918aafdbee3aa1b1f317c9763cb2bc91cc8d34) | [refund requested](https://lasna.reactscan.net/tx/0x041eb4e3ec4baff1abc1256fe5690107833e7c8bb45dfcba5f511a7d493d8e31) | [user refunded on Base](https://sepolia.basescan.org/tx/0xedf1d5649b67c52510964f8ad0d95746aaccba51282a7c043a5b8927991fb8c0) |

Per-loop latency in this run: L1 4.9 s, L2 2.6 s and 3.0 s, close to refund 3.3 s. The two Lasna `Filled` reactions are paired with the fills by block order.

### Latency over 100 fills

100 fills of 1 USDC on one order, `0x9a0f802e374c372cc2b1e95af14264522fd03727589bab42e4a54ca97bf2c63b`. All 100 fills matched 100 distinct repayments; the slowest one is included.

| Loop | n | p50 | p90 | p95 | p99 | max |
|---|---|---|---|---|---|---|
| L2: `Filled` (Unichain) → `Released` (Base) | **100** | **2.35 s** | 2.88 s | 3.14 s | 3.38 s | 8.20 s |
| L1: `OrderOpened` (Base) → `OrderRegistered` (Unichain) | 3 | 4.4 s | | | | 4.5 s |

How it is measured: wall clock, from the earlier of (our poller first sees the `Filled` log, our fill tx receipt returns) to the first poll that sees the matching `Released` log, matched by `fillKey`. Polling is every 250 ms on public RPCs, so each number carries up to about 0.25 s of observer noise. Raw rows: [`bench/results.csv`](bench/results.csv).

Illustrative steady-flow model (Little's law, not a measurement of real flow): at $100k/day, solver capital waiting for repayment averages about **$2.72** at the measured p50, versus about **$694** for a 10-minute bridge baseline, roughly 255x less.

### Cost

Measured from the receipts of every reactive transaction in the 100-fill run, plus the fixed surcharge Lasna adds per reaction: a `Filled` → `release` reaction is charged 0.030 lREACT, a cron tick about 0.015, and a whole 100-fill order costs **5.10 lREACT, or 0.051 per fill**, including cron, close and refund.

## Self-healing

A reactive contract that runs out of lREACT goes into debt and **receives nothing**: events are dropped, never replayed. Left alone that strands money, because Lasna will not refund without seeing every fill ("never refund by inference"). FillBond closes four holes:

| Lost / failed | Fix |
|---|---|
| `Filled` event | A closed order that is missing fills is marked stuck. Cron asks Unichain to `replayFills` (from the first unseen `fillSeq`, 25 per call, exponential backoff). Originals and replays are deduped by `(orderId, fillSeq)` in a bitmap, so each fill pays exactly once. |
| `OrderClosed` event | Lasna keeps retrying `close()` with backoff; `close()` on an already-closed order re-emits `OrderClosed` with no state change. |
| `OrderOpened` event | The order's owner can call `OriginSettler.reannounce(orderId)` (owner-only, 5-minute cooldown, so nobody can force billed reactions on Lasna). |
| Lasna→Base callback never lands (`release` / `refund`) | Base's own `Released` / `Refunded` events are receipts. Lasna re-requests any callback without one. Base is idempotent per `fillKey` and refunds once, and re-emits the receipt on a duplicate, so retries are safe. |

Replay is callback-only on purpose: an open replay function would let anyone force billed reactions on Lasna. Every retry loop backs off exponentially and gives up after 24 attempts, so a permanent fault can never keep cron billing forever; the owner resumes it with `rearmOrder(orderId)` or `rearm(key)` once the cause is fixed.

Both failure modes were run live on throwaway stacks of the final code:

- **The reactive contract runs out of lREACT** (drill A). It went into debt after fill 4 of 14, so only 3.03 of 14.14 had been repaid and the order never closed. After a top-up it requested the close, replayed the missing fills, and settled the order on its own **145 s later**, all 14 fills paid. [Log](bench/drill-lasna-debt-drillA.log).
- **A callback never lands** (drill B). The Origin settler ran out of ETH, so Base refused the release callbacks; Lasna kept them in its unacknowledged set and re-requested them once the settler was funded. The retries also drained the reactive contract's small reserve, which stalled the order a second time; after another top-up both failures healed and every order settled on Base's own books. [Log](bench/drill-origin-debt-drillB.log).

If the reactive contract is in debt: check `debt(address)` on the system contract (`0x8888…8888`), then `depositTo(address)` to fund it (anyone can), and wait one or two Cron100 ticks (about 110 s each). Audit record, mutation testing, gas pins and the full drill timelines are in [`docs/TECHNICAL.md`](docs/TECHNICAL.md).

## Contracts

Final deployment:

| Chain | Contract | Address |
|---|---|---|
| Reactive Lasna (5318007) | `FillBondReactive` | [`0xfD7e4b4A1251D49406A36Cedcfc12C9Da2EAc5Bf`](https://lasna.reactscan.net/address/0xfD7e4b4A1251D49406A36Cedcfc12C9Da2EAc5Bf) |
| Base Sepolia (84532) | `OriginSettler` | [`0x96f7c6918911ce9DD038C347511d62C7DE971068`](https://sepolia.basescan.org/address/0x96f7c6918911ce9DD038C347511d62C7DE971068) |
| Base Sepolia | `MockUSDC` | [`0xee0499d073e2A4f51f25dAB1D3aB66895EAC009F`](https://sepolia.basescan.org/address/0xee0499d073e2A4f51f25dAB1D3aB66895EAC009F) |
| Unichain Sepolia (1301) | `DestinationSettler` | [`0xB30EfEB6eF6371A3D407D8F30422B3EDf836f8a6`](https://sepolia.uniscan.xyz/address/0xB30EfEB6eF6371A3D407D8F30422B3EDf836f8a6) |
| Unichain Sepolia | `MockUSDC` | [`0xE1F479DDbb806eC0c6Eb30A267D033a5eB923702`](https://sepolia.uniscan.xyz/address/0xE1F479DDbb806eC0c6Eb30A267D033a5eB923702) |

Network constants: Base Sepolia callback proxy `0x476F44b11F5C942c58f4c8E3d0300E5710743585`, Unichain Sepolia callback proxy `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`, Lasna system contract `0x8888888888888888888888888888888888888888`.

| Contract | Function | Caller | What it does |
|---|---|---|---|
| `OriginSettler` | `open(order)` | user | escrows the input and emits `OrderOpened` |
| | `reannounce(orderId)` | order owner | re-emits `OrderOpened` if Lasna missed it |
| | `release(...)` / `refund(...)` | Lasna callback | repays a solver per fill / refunds the unfilled remainder, idempotent |
| | `coverDebt()` | anyone | pays the callback proxy debt from the settler's balance |
| `DestinationSettler` | `register(...)` | Lasna callback | makes the order fillable |
| | `reserve(orderId, amount)` | solver | reserves a slice and posts a 10% bond |
| | `fill(orderId, amount, repayOnOrigin)` | reserving solver | delivers to the recipient, returns the bond share, emits `Filled` |
| | `close(...)` / `replayFills(...)` | Lasna callback | closes at the deadline and slashes unfilled bonds / re-emits missing fills |
| | `sweep(orderId)` | anyone | frees expired reservations |
| `FillBondReactive` | `react(log)` | system contract | the four loops, receipts and retries |
| | `init(origin, dest)` | owner, once | subscribes to the exact settler addresses |
| | `rearm(key)` / `rearmOrder(orderId)` | owner | resumes a retry that reached its cap |

## Quick start

Requires [Foundry](https://book.getfoundry.sh/) and Node 22+.

```bash
  git clone --recurse-submodules https://github.com/space-rock/fill-bond.git && cd fill-bond
forge test                      # 122 tests, including the invariant suite
pnpm install
cp .env.example .env            # throwaway testnet keys only
```

Deploy in this order, then fund (lREACT comes from sending Ethereum or Base Sepolia ETH to the Reactive faucet):

```bash
forge script script/Deploy.s.sol --sig "deployReactive()" --rpc-url lasna --broadcast
forge script script/Deploy.s.sol --sig "deployBase()"     --rpc-url base_sepolia --broadcast
forge script script/Deploy.s.sol --sig "deployUnichain()" --rpc-url unichain_sepolia --broadcast
forge script script/Deploy.s.sol --sig "initReactive()"   --rpc-url lasna --broadcast

forge script script/Fund.s.sol --sig "fundBase()"     --rpc-url base_sepolia --broadcast
forge script script/Fund.s.sol --sig "fundUnichain()" --rpc-url unichain_sepolia --broadcast
DEPOSIT_WEI=5000000000000000000 forge script script/Fund.s.sol --sig "fundLasna()" --rpc-url lasna --broadcast
```

Run it:

```bash
pnpm scenario                                                          # the 3-solver demo, with explorer links
node --env-file=.env bench/latency.ts --drive --fills 100 --min-funds 6   # latency and exact cost
DEPLOY_DIR=deployments/drillA node --env-file=.env bench/recovery-drill.ts --mode lasna-debt    # recovery drills
DEPLOY_DIR=deployments/drillB node --env-file=.env bench/recovery-drill.ts --mode origin-debt --fills 6 --window 200
```

### Order timeline page

`web/index.html` is a static, read-only page that reads Base, Lasna and Unichain and shows one order's timeline, its fill-to-repayment latency and the on-chain books. It needs no wallet. Serve a copy that contains only the page and the public deployment manifests, bound to localhost, so the repo's `.env` is never exposed:

```bash
demo_dir=$(mktemp -d)
mkdir -p "$demo_dir/web" "$demo_dir/deployments/drillA" "$demo_dir/deployments/drillB"
cp web/index.html "$demo_dir/web/"
cp deployments/*.json "$demo_dir/deployments/"
cp deployments/drillA/*.json "$demo_dir/deployments/drillA/"
cp deployments/drillB/*.json "$demo_dir/deployments/drillB/"
python3 -m http.server --bind 127.0.0.1 --directory "$demo_dir" 8000
```

Open `http://127.0.0.1:8000/web/`: it loads the three-solver demo, and the **Example** dropdown switches to the two recovery drills.

The page is also published with GitHub Pages (`.github/workflows/pages.yml`, which ships only the page and the public deployment manifests): https://space-rock.github.io/fill-bond/web/

## Safety and trust model

| Property | How |
|---|---|
| Every callback is guarded | `onlyServiceProvider` + `onlyCallbackSender(reactive)` |
| Base keeps its own books | `released + refunded <= deposited`; `release` idempotent per `fillKey`; `refund` once, even against a rogue reactive contract |
| Unichain is the authority on fills | exclusivity, cap and deadline enforced there |
| A bad solver cannot stall an order | zero repay address rejected, minimum reservation of 1%, non-zero bond, solver slots freed as reservations settle |
| No order can make a reaction revert | order amounts capped at 2^128, fills at 2^96 |
| Refund waits for every fill | a missing fill triggers a replay request, never a refund by inference |
| Subscriptions are exact | six addresses, no wildcards; forged logs for a known order are ignored |
| Token movements are safe | SafeERC20 and a reentrancy guard on every function that moves tokens |

**Trust model.** Unichain is the authority on fills. Base keeps its own books and caps whatever Lasna asks for (`released + refunded <= deposited`, one payout per `fillKey`, one refund per order), so a faulty or malicious reactive contract can mis-direct payouts within an order's escrow but can never pay out more than was deposited. Lasna itself cannot independently prove a fill happened on Unichain; it trusts the authenticated `Filled` events from the exact settler address it is subscribed to.

**Scope.** Built for the buildathon: MockUSDC on testnets only, up to 8 concurrent reservations per order.

## Repository layout

```
src/         OriginSettler, DestinationSettler, FillBondReactive, MockUSDC, lib/ (types, constants, interfaces)
test/        unit, end-to-end, recovery, invariant and gas tests, plus a local Reactive simulator with fault injection
script/      Deploy, Fund and Scenario forge scripts
scripts/     mutation-check.py
bench/       scenario, latency, cost, recovery-drill and verification scripts, and the logs and CSVs they wrote
web/         the read-only order timeline page
docs/        technical notes: audit record, measurements and live-run evidence
deployments/ per-chain addresses; drillA / drillB are the recovery-drill stacks
```

## License

[MIT](LICENSE)
