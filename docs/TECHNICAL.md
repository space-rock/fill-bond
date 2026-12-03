# FillBond: technical notes

Audit record, measurements and live-run evidence behind the [README](../README.md).

Bonded, multi-solver settlement for cross-chain intents, run by Reactive Omni.

A user escrows tokens on **Base Sepolia**. Solvers reserve slices of the order with a bond and deliver on **Unichain Sepolia**. A reactive contract on **Reactive Lasna** repays each solver on Base a few seconds after their fill (**p50 2.35 s, p99 3.38 s over 100 live fills in one run**). A solver who reserves and doesn't deliver loses their bond to the order recipient, and the unfilled remainder is refunded automatically. If the reactive contract runs out of funds and drops events, or a callback never lands, it heals itself once the cause is fixed. Both failure modes were exercised live (below), and drill B ran both at once. The code went through two audits: every bug they found is fixed, and the test suite is proven able to catch them by mutation testing (99 of 99 mutants killed).

Hackathon: Reactive Omni Buildathon, track *Every Second Counts*. The design is ERC-7683-inspired; it is not ERC-7683 compliant.

## Results at a glance

| What | Result | Where |
|---|---|---|
| Fill → solver repaid (L2), 100 fills, one run | p50 **2.35 s**, p90 2.88 s, p99 3.38 s, max 8.20 s; 99 of 100 within 3.5 s | [Latency](#latency) |
| Open order → registered on Unichain (L1), 3 samples | 3.7 s, 4.4 s, 4.5 s | [Latency](#latency) |
| 3-solver scenario, all four loops live | A +404.00, B +353.50, C slashed 25, user refunded 252.50 | [Loops](#the-four-reactive-loops) |
| Reactive contract ran out of lREACT mid-order, then funded | healed on its own in 145 s, 14 of 14 fills paid, order settled | [Drill A](#drill-a-the-reactive-contract-runs-out-of-lreact) |
| Origin settler out of ETH, then the reactive contract out of lREACT too | both healed on their own after being funded; two orders settled on Base's books | [Drill B](#drill-b-a-callback-never-lands-origin-settler-out-of-eth) |
| Cost of a 100-fill order, charged on Lasna | **5.10 lREACT total, 0.051 per fill** (237 reactions) | [Cost](#what-it-costs-to-run-lreact-measured) |
| Tests | 122 tests, **99 of 99 mutants killed**, 96.1% line / 96.3% branch coverage, every reaction pinned under half of Lasna's gas cap | [Audit](#audits) |
| Audit fixes verified on the deployed contracts | zero repay address, undersized reservations and amounts above 2^128 all rejected on-chain | [Audit](#audits) |

## The problem

1. Solver capital is tied up until the origin chain repays them. With a bridge-style wait that's minutes of idle capital per fill.
2. A solver can claim an order and walk away, and nobody pays for the time that wastes.

FillBond makes repayment event-driven (`Filled` on Unichain triggers payout on Base through a reactive contract) and makes reservation costly (a 10% bond, slashed to the order recipient for any unfilled remainder).

## Architecture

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

### The four Reactive loops

Live 3-solver run on the final deployment, order `0x728a9f640aa591d5eab6924b373a3268dc0bc7626758d0ca2d7bb0d6be02b2e1`.

| # | Trigger | Reactive does | Callback | Tx hashes (trigger → Lasna → callback) |
|---|---|---|---|---|
| L1 | `OrderOpened` (Base) | stores the order | `register(...)` on Unichain | [open](https://sepolia.basescan.org/tx/0x31820763e107190e88c3bcd82eee95259af9a74cc6f0ff6f6c76fb105728b0c9) → [Lasna](https://lasna.reactscan.net/tx/0xa2e3d923995172b8cfb85280de5916d52699d0ba991dd10f0d3afbc1d2be5db1) → [register](https://sepolia.uniscan.xyz/tx/0xf2e43931271ac3ed07c7f13f1992459eb052fdc0818ef290b02a082870d8f6b9) |
| L2 | `Filled` (Unichain) | dedupes by `(orderId, fillSeq)`, computes payout | `release(...)` on Base, solver repaid (headline latency) | fill A [Unichain](https://sepolia.uniscan.xyz/tx/0x7b3da7eb624ecf4a53bcfdbba68c4bcc694f31971eb17694d422536b29fe51e8) → [Lasna](https://lasna.reactscan.net/tx/0x694e8575d86fe7f791261366d49137cae4ee12250ad6c702feabfd863eb1aa5a) → [release](https://sepolia.basescan.org/tx/0xa92ab8ffca0cea975623d028ece0533f34ee4560313482b6e2ffdb230b7e332d)<br>fill B [Unichain](https://sepolia.uniscan.xyz/tx/0xf64a90a6d1aa7742f604a0e127dd30c6defdce475cce8815b1af6fa54a056dcc) → [Lasna](https://lasna.reactscan.net/tx/0xd87dc1a768a1002d74cc4bdc2d327330a109391c6b76bb7f876000cad04264b0) → [release](https://sepolia.basescan.org/tx/0xde981739378511c98a807653f0b56d1132529d405275954f9ebe0aa581c5bd1b) |
| L3 | cron tick after `fillDeadline` | finds orders past due | `close(...)` on Unichain | cron tick → [Lasna](https://lasna.reactscan.net/tx/0x057cb034a6ef864eec6a335a73fec76e4eefd350f2ae63f029eda08446924738) → [close + slash](https://sepolia.uniscan.xyz/tx/0x1615c9c1df88066cdcab7530f4918aafdbee3aa1b1f317c9763cb2bc91cc8d34) |
| L4 | `OrderClosed` (Unichain) | reconciles total fill, computes refund | `refund(...)` on Base | [close](https://sepolia.uniscan.xyz/tx/0x1615c9c1df88066cdcab7530f4918aafdbee3aa1b1f317c9763cb2bc91cc8d34) → [Lasna](https://lasna.reactscan.net/tx/0x041eb4e3ec4baff1abc1256fe5690107833e7c8bb45dfcba5f511a7d493d8e31) → [refund](https://sepolia.basescan.org/tx/0xedf1d5649b67c52510964f8ad0d95746aaccba51282a7c043a5b8927991fb8c0) |

Reserve txs: [A](https://sepolia.uniscan.xyz/tx/0x730a101cbd148e217d1ef218ceb0b96cfb397cc7d19b4ba4e891c6a94603b6dd), [B](https://sepolia.uniscan.xyz/tx/0xeb906cb783dd813cbb1b1cb7cc1e436d436d5d6da33f13cfec7b1ad95991202c), [C](https://sepolia.uniscan.xyz/tx/0x1a2f9a2b59531bf26f0d4bbc0851f94d2ac64ce28c8fb443416a0813f250fb25). The two Lasna `Filled` reactions are in consecutive blocks (9845709 and 9845710); which belongs to which fill is matched by block order. Every Lasna transaction of this run, with the event that triggered it, is listed in [`bench/lasna-txs-scenario.txt`](../bench/lasna-txs-scenario.txt) (`node --env-file=.env bench/lasna-txs.ts --from <block> --to <block>` produces it for any range). Per-loop latency in this run: L1 4.9 s, L2 2.6 s and 3.0 s, close to refund 3.3 s. The same scenario also ran through the Foundry script (`script/Scenario.s.sol`: `openOrder`, then `reserveAndFill` in a single run so the 30 s reservation window cannot lapse) with identical outcome, order `0x26f8df14577f7a53faf604e1fd97d66e5d72be8d7b2fc27d5be09192960b5786`: Base released 757.5 + refunded 252.5 = deposited 1010 ([`bench/forge-scenario.verify.txt`](../bench/forge-scenario.verify.txt)).

| Solver | Reserves | Does | Result |
|---|---|---|---|
| A | 400 (bond 40) | fills 400 | repaid 404.00 on Base, bond returned |
| B | 350 (bond 35) | fills 350 | repaid 353.50 on Base, bond returned |
| C | 250 (bond 25) | nothing | slashed 25, paid to the order recipient (the user in this run) |
| User | | | refunded 252.50 on Base |

Payout rule, identical everywhere: `payout(fill) = fill * inputAmount / outputAmount` (floor). `refund = inputAmount - Σ payouts`, so rounding dust goes to the user. Each fill has a stable key, `fillKey = keccak256(abi.encode(orderId, fillSeq))`, so a replayed fill can never be paid twice. That key is computed in Solidity (Base and Lasna) and in TypeScript (the benchmark), so fixed vectors, including one produced live by Base, are pinned in both languages (`test/CrossLang.t.sol`, `bench/selftest.ts`).

### Omni specifics used

- Callbacks use `SYSTEM.requestCallbackV_1_0(...)`; the legacy `Callback` event is deprecated.
- The proxy overwrites the first argument of every callback payload with the reactive contract's address, so every callback function takes an `address` first and is guarded by `onlyServiceProvider` **and** `onlyCallbackSender(reactive_)`.
- `react()` is guarded by `onlySystem`, and subscriptions are to exact contract addresses (six, no wildcards).
- `react()` subscribes and unsubscribes at runtime, which is how the adaptive cron below works.
- The reactive contract is deployed first; settlers take its address as their immutable callback sender; a one-shot owner-only `init()` then subscribes to the exact settler addresses.
- A reactive transaction is capped at 900,000 gas on Lasna. A failed one is still billed and cannot drain its own backlog, so every reaction is gas-pinned under half the cap in the tests, and each cron tick does a bounded amount of work (at most 5 close/replay requests and 5 receipt retries).

### Adaptive cron

Cron is billed on every tick whether or not it does anything, so the reactive contract picks the cheapest tick that still closes orders promptly:

| Mode | Tick | Used when |
|---|---|---|
| off | none | nothing is awaiting close, stuck or unacknowledged |
| slow | Cron100 (~110 s) | waiting for a far deadline, or retrying / replaying |
| fast | Cron10 (~11 s) | an order awaiting close is within 150 s of its deadline, or overdue |

Live proof from the scenario above, from the contract's own `CronModeChanged` events: slow at order open (Lasna block 9845691), fast near the deadline (9845801), back to slow when the close landed (9845883), off after the refund receipt (9845884). In the 100-fill run 25 cron ticks fired (18 fast, 7 slow) over 795 Lasna blocks, where a fixed Cron10 would have fired about 79; at the measured per-tick charge that is about 0.38 lREACT instead of 1.23.

## Self-healing

A reactive contract that runs out of lREACT goes into debt and **receives nothing**: events are dropped, never replayed. Left alone that strands money, because Lasna will not refund without seeing every fill ("never refund by inference"). FillBond closes four holes:

| Lost / failed | Fix |
|---|---|
| `Filled` event | A closed order that is missing fills is marked stuck. Cron asks Unichain to `replayFills` (from the first unseen `fillSeq`, 25 per call, exponential backoff). Originals and replays are deduped by `(orderId, fillSeq)` in a bitmap, so each fill pays exactly once. |
| `OrderClosed` event | Lasna keeps retrying `close()` with backoff; `close()` on an already-closed order re-emits `OrderClosed` with no state change. |
| `OrderOpened` event | The order's owner can call `OriginSettler.reannounce(orderId)` (owner-only, 5-minute cooldown, so nobody can force billed reactions on Lasna). |
| Lasna→Base callback never lands (`release` / `refund`) | Base's own `Released` / `Refunded` events are receipts. Lasna re-requests any callback without one. Base is idempotent per `fillKey` and refunds once, and re-emits the receipt on a duplicate, so retries are safe. |

Replay is callback-only on purpose: an open replay function would let anyone force billed reactions on Lasna. Lasna only asks for a replay when an order is genuinely stuck.

**Retries are bounded.** Every retry loop (close, replay, receipts) backs off exponentially and gives up after 24 attempts, so a permanent fault can never keep cron billing forever. Lasna emits `CloseAbandoned` / `ReplayAbandoned` / `CallbackAbandoned`, keeps the item, and the owner resumes it with `rearmOrder(orderId)` or `rearm(key)` once the cause is fixed. A late receipt for an abandoned callback still clears it.

**Local proof.** Two fuzz tests drop arbitrary logs and callbacks (including receipts): any pattern of up to 20 lost messages of each kind heals with no operator action at all, and up to 64 lost messages of each kind converge once an operator re-arms. Both assert that funds fully settle (`released + refunded == deposited`, empty escrow and bonds) with nothing left retrying, stuck or subscribed to cron.

### Drill A: the reactive contract runs out of lREACT

Throwaway stack `deployments/drillA` (final code), reactive funded with only 0.12 lREACT, 14 fills of 1 USDC. Full log: [`bench/drill-lasna-debt-drillA.log`](../bench/drill-lasna-debt-drillA.log); end state: [`bench/drill-lasna-debt-drillA.verify.txt`](../bench/drill-lasna-debt-drillA.verify.txt); the reactive contract's own events: [`bench/lasna-events-drillA.txt`](../bench/lasna-events-drillA.txt). Order `0x86f0d74328b3a1007665e05f92f676f364537bb5a9adaf7365cc319e5500155c` ([open](https://sepolia.basescan.org/tx/0xda233b25d94161dea4a6d9dd8fb52685ba312c70d6a1c400022ba9783df35afc)).

| Step | What happened |
|---|---|
| Fills 1 to 4 | The reactive contract went into debt after fill 4 (debt 0.0292 lREACT) and stopped receiving events |
| Stuck | All 14 fills happened on Unichain, but only 3.03 of 14.14 had been repaid on Base and the order was never closed; nothing moved for the 4 minutes the drill waited past the deadline |
| Fund | [`depositTo`](https://lasna.reactscan.net/tx/0x3000d3290d1b386b0252b2c2b8d12e4408a6b18740785e36563218bdbb162e7d) (1.0 lREACT) cleared the debt |
| Heal | Cron [requested the close](https://lasna.reactscan.net/tx/0x7993e1c88489ffe0c6725a1b24787b77ec00ae552ccb17dd677bc1e8e847f3b4) (28 blocks after funding), then [requested a replay](https://lasna.reactscan.net/tx/0x3240e6a2a03ddd55d5ba492d9e55b7d6af64da469bf9a3da4cab9095bafe5e0c) (128 blocks), and the [closing refund](https://sepolia.basescan.org/tx/0xc3a66a932590bc0872764b78d2310046b388b22d2bcf0a26959a87ea94ac11ff) landed on Base (zero, because every fill had been paid) |
| End state | **145 s after funding**: Base `released 14.14 = deposited 14.14`, refunded 0 (all 14 fills paid), closed out; Unichain `fillCount 14`; reactive debt 0, stuck 0, unacknowledged 0, cron off |

The 145 s is two Cron100 ticks (close, then replay) at about 110 s each, the price of the cheaper tick.

### Drill B: a callback never lands (Origin settler out of ETH)

Throwaway stack `deployments/drillB` (final code), Origin settler deliberately given no ETH, 6 fills. Full log: [`bench/drill-origin-debt-drillB.log`](../bench/drill-origin-debt-drillB.log); end state of both orders: [`bench/drill-origin-debt-drillB.verify.txt`](../bench/drill-origin-debt-drillB.verify.txt); the reactive contract's events: [`bench/lasna-events-drillB.txt`](../bench/lasna-events-drillB.txt). Order `0x994aa77bf754c5fa22bd7d922a8f5de503b5a0d1ebd2de71f779f1bba6b18a7e` ([open](https://sepolia.basescan.org/tx/0xaf9fee80acfdeda492a7afd879e0cec17bc49c8c627cb1248ad34c0d586f76ed)).

This drill did not go to plan, and what happened is the more useful result. The first attempt crashed after opening order `0x005c563f3256b0b0940d5573574099e3de1e74d56d224c0c92f0d8713ce7d15b`: the script tried to send 0.01 ETH to the Origin settler and the deployer had less Base ETH than that (the debt to cover was 1.2e-6 ETH, so the script now sends 0.002 ETH by default, `--origin-fund`). That stranded order was still open when the second attempt started, so both orders were drawing on one small reactive reserve (0.3054 lREACT at the start of the second run).

| Step | What happened |
|---|---|
| Fills | None of the 6 `release` callbacks landed on the new order (0 of 6.06 repaid); the Origin settler then owed the callback proxy 1,155,640,200,000 wei and further callbacks were refused |
| Detected | Lasna held **12 callbacks with no receipt** across the two orders (`unackedCount() = 12`) |
| Fix 1 | [funded the settler](https://sepolia.basescan.org/tx/0x26f5ec508b7fba86db8c3f60717d0676e48eb660641cd85375c28ec87956abb7) and called [`coverDebt()`](https://sepolia.basescan.org/tx/0x4405335b4fcc3d36e51673b21aa149ebf13dfabde955c83ffbe732d200f161d3) (debt back to 0); Lasna's retry loop re-requested the unacknowledged callbacks (5 `CallbackRetried` per tick) and 4 of the 6 fills were repaid |
| Second failure | The retries and cron ticks used up the small lREACT reserve: the reactive contract went into debt (0.0150 lREACT, reserve 0.0065) and the order stalled at 4.04 of 6.06 repaid. The script's 900 s healing wait ended with `HEALED false` at 10:57:12 and that line is left in the log |
| Fix 2 | [`depositTo`](https://lasna.reactscan.net/tx/0x12da75e1d4b0b4184a863a18a29aed547e445e0e400ff7d7cfcafa9b4e9ea932) of 0.4 lREACT at 10:57:38 |
| Heal | The two missing releases landed 3 to 4 s after the top-up; Lasna then [requested the close](https://lasna.reactscan.net/tx/0x8cfea03a7e820fbd9d5c9c2f99c913113796ff9f6cef406702854e601355e12a) and re-requested the remaining callbacks. The stranded first order finished 81 s after the top-up (last release 10:58:59) |
| End state | Both orders settled on Base's own books: `released 6.06 = deposited 6.06`, closed out; Unichain `fillCount 6` each; reactive debt 0, stuck 0, unacknowledged 0, cron off, 0.18 lREACT left ([verify file](../bench/drill-origin-debt-drillB.verify.txt)) |

Two things this shows. A failed callback keeps costing lREACT until the cause is fixed, so a reactive reserve of well under 1 lREACT does not survive a long Origin outage; and nothing was lost when it didn't, because debt, retries and receipts compose: each failure healed once its cause was funded.

### Runbook: the reactive contract is in debt

1. Check `debt(address)` on the system contract (`0x8888…8888`) for the reactive address.
2. Fund it: `cast send 0x8888888888888888888888888888888888888888 "depositTo(address)" <reactive> --value <lREACT>`. Anyone can do this; it clears debt first, then credits reserves.
3. Wait one or two Cron100 ticks (about 110 s each). It retries `close()`, replays missing fills and re-requests unacknowledged callbacks. Budget about 0.05 lREACT per fill that has to be replayed.
4. If Lasna gave up on something after a very long outage (it emits `CloseAbandoned`, `ReplayAbandoned` or `CallbackAbandoned`), the owner calls `rearmOrder(orderId)` or `rearm(key)`.
5. If the order was never learned by Lasna (a lost `OrderOpened`), the order owner calls `OriginSettler.reannounce(orderId)`.
6. If the Origin settler is the one that ran out of ETH, send it ETH and call `coverDebt()`.
7. Check the result: `DEPLOY_DIR=<dir> node --env-file=.env bench/verify-order.ts --order <orderId>` prints Base's books, Unichain's fill count and the reactive contract's health.

## Latency

Single run on the final deployment: 100 fills of 1 USDC on one order, `0x9a0f802e374c372cc2b1e95af14264522fd03727589bab42e4a54ca97bf2c63b`. Raw rows in [`bench/results.csv`](../bench/results.csv), run log in [`bench/latency-run.log`](../bench/latency-run.log). The order settled on its own afterwards: released 101.00 + refunded 10.10 = 111.10 = deposited ([`bench/latency-order.verify.txt`](../bench/latency-order.verify.txt)).

| Loop | n | p50 | p90 | p95 | p99 | max |
|---|---|---|---|---|---|---|
| L2: `Filled` (Unichain) to `Released` (Base) | **100** | **2.35 s** | 2.88 s | 3.14 s | 3.38 s | 8.20 s |
| L1: `OrderOpened` (Base) to `OrderRegistered` (Unichain) | 3 | 4.4 s | | | | 4.5 s |

All 100 fills matched 100 distinct releases, with no negative deltas; 92 of the 100 were repaid within 3 s and 99 within 3.5 s. The one slow fill (number 85, 8.20 s) is left in. The Lasna reactions for this run emitted exactly 100 `Released` receipts (no retries were needed).

How it is measured: wall clock, from the earlier of (our poller first sees the `Filled` log, our fill tx receipt returns) to the first poll that sees the matching `Released` log, matched by `fillKey = keccak256(abi.encode(orderId, fillSeq))`. Polling is every 250 ms on public RPCs, so each number carries up to about 0.25 s of observer noise. A second view with no polling, using only block timestamps (Base release block minus Unichain fill block, 1 s granular), gives p50 1 s and max 8 s, consistent with the first. L1 has 3 samples and is not a distribution.

**Other runs of the same path.** This is the second 100-fill run. The first, on the same contracts before the final overflow fix, measured p50 2.36 s but had one network stall: fills 14 to 20 showed 28.3, 24.1, 18.4, 15.0, 11.6, 8.2 and 4.7 s, a staircase, meaning all seven releases landed on Base together after one freeze of about 30 s, then fill 21 onward was back at 2 to 3 s. Lasna had requested each of those releases within about a second of the Unichain fill, so the delay was in the Reactive network's delivery of the callbacks to Base, and Base absorbed the duplicate releases that Lasna's receipt retry then sent. Its p95 was 8.21 s, p99 24.08 s and max 28.31 s ([`bench/archive/pre-F1/results.csv`](../bench/archive/pre-F1/results.csv), [`latency-run.log`](../bench/archive/pre-F1/latency-run.log)). Two earlier runs of 66 and 26 fills are in [`bench/archive`](../bench/archive). The typical figure is stable (p50 2.25 to 2.44 s across all of them); the tail depends on the network on the day, and a run can contain a stall like that one.

Illustrative steady-flow model (Little's law, not a measurement of real flow): at $100k/day, solver capital waiting for repayment averages about **$2.72** at the measured p50, versus about **$694** for a 10-minute bridge baseline, roughly 255x less.

## What it costs to run (lREACT, measured)

`bench/measure-costs.ts` scans Lasna blocks for every reactive transaction a contract paid for, classifies each by the event that triggered it, and reads the receipt. Over the 100-fill run (Lasna blocks 9846582 to 9847376, 237 reactions, [`bench/costs-bench.json`](../bench/costs-bench.json)):

| Reaction | Count | Avg gas | Avg tx cost | Avg **charged** |
|---|---|---|---|---|
| `Filled` → `release` | 100 | 243,199 | 0.0243 | **0.0302** |
| `Released` receipt | 100 | 80,479 | 0.0080 | 0.0139 |
| cron10 tick | 18 | 96,226 | 0.0096 | 0.0155 |
| cron100 tick | 7 | 88,923 | 0.0089 | 0.0148 |
| `OrderClosed` → `refund` | 4 | 287,881 | 0.0288 | 0.0346 |
| `OrderOpened` → `register` | 4 | 223,416 | 0.0223 | 0.0282 |
| `Refunded` receipt | 4 | 84,518 | 0.0085 | 0.0143 |

"Tx cost" is gas used times gas price (100 gwei) from the receipt, 3.711 lREACT in total. "Charged" is what the contract actually paid: the reserves-plus-balance drop over the run was **5.098 lREACT**. Lasna's fee is `price × (gasUsed + K)` with a fixed surcharge `K` (100,000 gas on the system contract, read on-chain); the measured difference works out to **0.00586 lREACT per reaction**, which is the surcharge added in the last column. All-in, a 100-fill order costs **0.0510 lREACT per fill** as charged, including the 3 latency-sample orders, all cron ticks, close and refund. The 3-solver scenario cost 0.2193 lREACT in tx gas (17 reactions, [`bench/costs-scenario.json`](../bench/costs-scenario.json)).

**Gas against Lasna's cap.** A reactive transaction above 900,000 gas fails and is still billed, so `test/Gas.t.sol` runs each reaction against a mock system contract that only emits the callback request (as the real one does) and fails if any exceeds 450,000. Results: `OrderOpened` 214,008; first `Filled` (new bitmap word, new receipt) 254,982; later `Filled` 186,589; `Released` receipt 76,764; `OrderClosed` → refund 262,360; worst-case cron tick (5 close requests plus 5 receipt retries across 6 overdue orders and 18 pending receipts) 298,295; replay tick scanning a 2100-fill order 194,185. The live averages above (243k for a `Filled`) agree with the first-fill figure.

## Audits

The finished system was audited twice, end to end: contracts read line by line, every test judged on whether it could actually fail, and the whole thing mutation-tested. Everything was redeployed and re-verified live after each pass.

### Contract bugs found and fixed

| # | Bug | Fix | Regression tests |
|---|---|---|---|
| B1 | `fill` accepted `repayOnOrigin = address(0)`. Base's `release` then reverts forever, Lasna retried it forever, and every failed callback is still billed to the Origin settler: one cheap fill could drain lREACT and Origin ETH. | `ZeroRepay` check in `fill` | `test_B1_*`, live check |
| B2 | Every retry loop on Lasna was unbounded, so any persistent failure kept cron billing indefinitely. | Exponential backoff and a 24-attempt cap on close, replay and receipt retries; `*Abandoned` events; owner `rearm` / `rearmOrder`; a late receipt still clears an abandoned entry | `test_B2_*`, two convergence fuzz tests |
| B3 | Reservations under 10 base units carried a zero bond, and the 8-solver cap counted distinct solvers ever, never freed. Eight free sybil reservations could block honest solvers from an order at no cost. | Minimum reservation of 1% of the order (or exactly what is left), a non-zero bond, and a cap on *concurrent* reservations with slots freed as reservations settle or expire | `test_B3_*`, live check |
| F1 | `open` accepted any amount. Lasna computes `fill × inputAmount` with checked arithmetic, so an order with an input amount above about 2^160 made every `Filled` reaction for it revert, and a reverted reaction is still billed: the same class of drain as B1. | `AmountTooLarge`: `open` rejects either amount above `uint128.max`. With fills already capped at `uint96`, the payout product cannot overflow | Origin and Coverage tests (rejects 2^128, accepts exactly 2^128 − 1, a maximum-size order is processed end to end), a payout fuzz test, live check |

Also changed as a result: a cron tick now does at most 5 close/replay requests plus 5 receipt retries (it was 10 + 10), so a worst-case tick stays well inside Lasna's 900k-gas cap; and the per-log `seen` mapping was removed, because mutation testing showed it redundant (every handler is already idempotent on its own key) and it cost a storage write per reaction.

### How the test suite was audited

- **Mutation testing** (`scripts/mutation-check.py`): 99 one-line bugs injected one at a time across the three contracts (auth modifiers, deadline comparators, bond and slash maths, caps, dedupe, refund formula, every retry loop, the 2^128 and 2^96 amount caps, the reservation minimum, the reannounce cooldown), each run against the suite. **All 99 are killed** (run in an isolated copy so the working tree is never mutated). The script's header lists the mutants it deliberately leaves out because they cannot change behaviour (the old log-level dedupe, an early return for refunded orders, a bond-return clamp), so "killed" is never confused with "not tried". Along the way it found real gaps in the suite: a test whose bare `expectRevert()` passed for the wrong reason (the token balance ran out, not the guard under test), missing tests for the close grace period and for forged logs about a *known* order, and seven deadline-boundary bugs that had only ever been caught by accident by one fuzz test. A deterministic test now pins each of them.
- **No more wrong-reason passes.** No test uses a bare `vm.expectRevert()`; each names the exact error.
- **No silent callback failures.** The simulated network swallows callback reverts like the real one does, so every test that delivers callbacks now fails if any callback reverts (none did).
- **Gas is pinned.** The harness's mock system contract stores every callback payload, which made reaction gas in the tests several times too high to say anything about the 900k cap, so no test checked it. `test/Gas.t.sol` uses an event-only mock and fails if any reaction or the worst cron tick passes 450,000 gas.
- **Cross-language check.** `fillKey` is computed in Solidity and TypeScript; fixed vectors (one produced live by Base) must agree in both (`pnpm selftest`, `test/CrossLang.t.sol`).
- **Invariants are a real safety net.** Ten properties (Base books, solvency on both chains, no stranded bond on a settled reservation, the recipient receives exactly fills plus slashes, Base tokens are conserved, the solver cap holds, and an independent ledger against a *rogue reactive contract* that sends arbitrary, oversized and reused callbacks). Run alone, they kill 13 of the 14 accounting mutants (they killed 4 before); the 14th only changes *when* a bond comes back, which unit tests pin.
- **Stable across seeds.** The full suite passes with the default seed and with fuzz seeds 1 and 777 at 1,000 runs.
- **Coverage:** 96.1% of lines, 96.3% of statements and 96.3% of branches over all contracts (`forge coverage --ir-minimum`, fuzz and invariant tests included). What is left is defensive code that cannot be reached, such as the bond-return clamp, which a fuzz test proves unnecessary.
- **Arithmetic fuzz:** payouts never exceed the input for any split of an order, a full fill pays exactly the input, bond returns never exceed what is left, and under the amount caps the payout can never overflow.

### Verified on the deployed contracts

`bench/protections-check.ts` ([`bench/protections-check.log`](../bench/protections-check.log)) shows, for each protection, both an `eth_call` naming the exact custom error and a real mined transaction that reverted:

| Attempt | Result on-chain |
|---|---|
| `open` with `inputAmount = 2^128` | `AmountTooLarge`, [mined and reverted](https://sepolia.basescan.org/tx/0x9b9e82e4c2dd1ae91e9878254d9bb7fd7d56e263f0341cc960680d977911e45b) |
| `open` with `outputAmount = 2^128` | `AmountTooLarge`, [mined and reverted](https://sepolia.basescan.org/tx/0x809b289316a8ed6417f0b0cd84a01bb3b9b9c05cecc4de61683404b3b00e3c5f) |
| `fill(..., repayOnOrigin = 0x0)` | `ZeroRepay`, [mined and reverted](https://sepolia.uniscan.xyz/tx/0x247507d32413da0ac899626c3b15a3f2c07924eea9a9ae90cabdfbe431756ac2) |
| `reserve` of 0.5 USDC on a 100 USDC order | `ReservationTooSmall`, [mined and reverted](https://sepolia.uniscan.xyz/tx/0x8487a6c0f5dce8de3eac7f91ca2c587c57c02db3f0d8a16c431b3038552d7de5) |
| `reserve` of exactly 1% (1 USDC) | [accepted](https://sepolia.uniscan.xyz/tx/0x76f603e764f334adc25c9ae8a4ef616cadecf2b7b5b5573be54d82dafdc6b9ce), bond exactly 100000 (10%) |

### Web timeline page

`web/index.html` is a static, read-only page: give it an order id and it reads Base, Lasna and Unichain and shows one timeline, the fill-to-repayment latency, and the current on-chain books for each chain. Serve the repo root and open `/web/`: it loads the main 3-solver demo straight away, and the **Example** dropdown switches to the drill A and drill B orders (it fills in the stack, order id and open tx for you). For any other order, choose "Custom", pick the stack the order was created on, and paste its order id and open tx on Base; links also work as `/web/?order=0x…&tx=0x…&stack=deployments/drillA`. It was loaded in Chrome against all three final-stack orders (main, drill A, drill B) and the books it shows match the chain (for the main order: deposited 1010, released 757.5, refunded 252.5, slash 25, the cron mode changes above).

### Conformance to the original plan

| Plan item | Status |
|---|---|
| Order struct, payout rule, orderId | as specified (`src/lib/Types.sol`) |
| OriginSettler: `open`, `release`, `refund`, `coverDebt` | as specified, plus `reannounce` and the amount cap |
| DestinationSettler: `register`, `reserve`, `fill`, `close`, sweep | as specified; `close` also takes the deadline (so an order whose `register` was lost can still close), plus `replayFills` and the reservation minimum |
| FillBondReactive and the four loops | as specified, with `requestCallbackV_1_0` instead of the deprecated `Callback` event, an adaptive cron, six subscriptions, receipts and bounded retries |
| Safety rules | all implemented and tested (table below) |
| Repo layout, including `Scenario.s.sol` | done; `Scenario.s.sol` ran live |
| Test cases listed in the plan, invariants at 256 x 200 | all present; 122 tests in total |
| Deploy order | as specified (reactive first, then settlers, then `init`) |
| Latency benchmark, at least 100 fills, p50/p95/p99 | 100 of 100 in one run |
| Capital-efficiency line, labelled illustrative | included |
| README with loops, hashes, numbers, addresses, safety | this file |
| Web timeline page (stretch) | built |
| Demo video | to be recorded by the team |

## Tests

122 tests pass locally, in 13 suites:

| Suite | Tests | What it covers |
|---|---|---|
| `OriginTest` | 18 | open (including the amount cap), release, refund, reannounce, idempotency, auth, debt |
| `DestinationTest` | 26 | register, reserve, fill, close, sweep, bonds, slashing, replay |
| `ReactiveTest` | 14 | subscriptions, the four loops, forged logs, dedupe |
| `EndToEndTest` | 5 | single-solver and the exact 3-solver amounts, lost register, every callback's auth |
| `CronTest` | 6 | slow/fast/off modes, grace period, replay scan across bitmap words |
| `RecoveryTest` | 12 | lost fill / close / open, ack retries, and the two convergence fuzz tests |
| `HardeningTest` | 16 | regression tests for B1 to B3, caps, re-arm, backoff |
| `BoundariesTest` | 6 | every deadline and expiry boundary, check ordering |
| `CoverageTest` | 10 | branches the coverage report showed untested, the bounded work per tick, maximum-size orders |
| `MathTest` | 4 | arithmetic fuzz, including the overflow bound |
| `GasTest` | 3 | every reaction and the worst cron tick under half of Lasna's gas cap |
| `CrossLangTest` | 1 | fixed `fillKey` vectors shared with the TypeScript benchmark |
| `InvariantsTest` | 1 (10 invariants, 256 runs x 200 calls) | solvency, books, conservation, rogue reactive |

The local harness (`test/Harness.sol`) is our own model of the Reactive system contract and callback proxy, because the official `reactive-test-lib` targets the legacy `Callback` event. It also injects faults (drop a log, drop a callback). The live runs above are what exercised the real system contract and proxies.

## Safety

| Property | Verified by |
|---|---|
| Every callback is guarded by `onlyServiceProvider` + `onlyCallbackSender(reactive)` | unit and end-to-end tests with exact errors; mutation-tested |
| Base keeps its own books: `released + refunded <= deposited`; `release` idempotent per `fillKey`; `refund` once, even against a rogue reactive contract | unit tests, invariants, and live (`bench/verify-order.ts` on the benchmark order, the scenarios and both drills) |
| Unichain is the authority on fills (exclusivity, cap, deadline) | unit tests, boundary tests, invariants |
| A solver cannot make Base's release impossible (zero repay address rejected) and cannot hold solver slots for free (minimum reservation, non-zero bond, slots freed) | regression tests and live protections check |
| No order can make a reaction revert: amounts are capped at 2^128, fills at 2^96, so the payout product cannot overflow | fuzz test, mutation-tested, live protections check |
| Refund only after an authenticated `OrderClosed` and as many distinct fills as `fillCount`; a missing fill triggers a replay request, never a refund by inference | recovery tests and live (drill A) |
| Every retry loop is bounded, so a permanent fault cannot bill forever | hardening tests, convergence fuzz |
| Every reaction stays well under Lasna's gas cap | gas tests, live averages |
| `close()` is a no-op when early, so a Lasna/Unichain clock mismatch only causes a retry | unit and boundary tests |
| If `register` never lands, `close()` closes the order at its deadline with zero fills and a full refund | unit test |
| Exact-address subscriptions; forged logs for a known order are ignored; payout dedupe on `(orderId, fillSeq)` | reactive tests, mutation-tested |
| Event reordering and duplicates (event ordering into `react()` is not documented upstream): refund waits for every fill, payouts dedupe | recovery tests, convergence fuzz |
| All timers use `block.timestamp` | code |
| SafeERC20 and a reentrancy guard on every function that moves tokens | code |

## Deployed addresses

Final stack (audited code):

| Chain | Contract | Address |
|---|---|---|
| Reactive Lasna (5318007) | FillBondReactive | `0xfD7e4b4A1251D49406A36Cedcfc12C9Da2EAc5Bf` |
| Base Sepolia (84532) | OriginSettler | `0x96f7c6918911ce9DD038C347511d62C7DE971068` |
| Base Sepolia | MockUSDC | `0xee0499d073e2A4f51f25dAB1D3aB66895EAC009F` |
| Unichain Sepolia (1301) | DestinationSettler | `0xB30EfEB6eF6371A3D407D8F30422B3EDf836f8a6` |
| Unichain Sepolia | MockUSDC | `0xE1F479DDbb806eC0c6Eb30A267D033a5eB923702` |

Throwaway drill stacks (same code, kept so the evidence above can be re-checked): `deployments/drillA` (reactive `0x9cB65a8eb84717F24B49ad5C6fE64DcdcC80e350`, origin `0xAC09f731f1Be15EddDCb9e1CE5C24D7573CDEca1`, destination `0x4c082C53C07dfECd24AB36b6AE5D7d2059888930`) and `deployments/drillB` (reactive `0xa9C14027754e811Ae533c19478782aBaeFcE05a9`, origin `0x676ed5F1D5493dF2A38d3c5976164E8AA5a32572`, destination `0xEADa0ACEA7493Fc475c4A89425114C1a0029E9FC`). Earlier development stacks, from before the audits, are retired in `deployments/previous` through `previous-5`.

Constants: Base Sepolia callback proxy `0x476F44b11F5C942c58f4c8E3d0300E5710743585`, Unichain Sepolia callback proxy `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`, Lasna system contract `0x8888888888888888888888888888888888888888`.

## Layout

```
src/         MockUSDC, OriginSettler, DestinationSettler, FillBondReactive, lib/ (types, constants, interfaces)
test/        Harness (local Reactive simulator + fault injection) and the 13 suites above
script/      Deploy, Fund, Scenario (forge scripts; DEPLOY_DIR keeps a throwaway stack apart)
scripts/     mutation-check.py (the mutation harness)
bench/       scenario.ts, latency.ts (latency + exact cost), measure-costs.ts, recovery-drill.ts, verify-order.ts, protections-check.ts,
             lasna-txs.ts / lasna-events.ts (reactive txs and events by block range), fillkey.ts + selftest.ts, and the logs and CSVs they wrote
web/         index.html, the read-only order timeline page
deployments/ per-chain JSON written by Deploy.s.sol; drillA / drillB; previous* are retired stacks
```

## Reproduce

Requires [Foundry](https://book.getfoundry.sh/) and Node 22+.

```bash
forge install Reactive-Network/reactive-lib-omni OpenZeppelin/openzeppelin-contracts foundry-rs/forge-std
forge test -vv                         # all 122 tests
forge test --gas-report
forge test --match-contract GasTest -vv   # the reaction gas numbers
python3 scripts/mutation-check.py      # inject 99 bugs one at a time; every one must be killed (about an hour)
forge coverage --ir-minimum --no-match-coverage "test|script"
pnpm selftest                          # fillKey vectors agree with Solidity

cp .env.example .env                   # throwaway testnet keys only
pnpm install

# deploy, in this order
forge script script/Deploy.s.sol --sig "deployReactive()" --rpc-url lasna --broadcast
forge script script/Deploy.s.sol --sig "deployBase()"     --rpc-url base_sepolia --broadcast
forge script script/Deploy.s.sol --sig "deployUnichain()" --rpc-url unichain_sepolia --broadcast
forge script script/Deploy.s.sol --sig "initReactive()"   --rpc-url lasna --broadcast

# fund (lREACT: send Ethereum or Base Sepolia ETH to the Reactive faucet, roughly 100 lREACT per ETH)
forge script script/Fund.s.sol --sig "fundBase()"     --rpc-url base_sepolia --broadcast
forge script script/Fund.s.sol --sig "fundUnichain()" --rpc-url unichain_sepolia --broadcast
DEPOSIT_WEI=5000000000000000000 forge script script/Fund.s.sol --sig "fundLasna()" --rpc-url lasna --broadcast
forge script script/Fund.s.sol --sig "checkDebt()"    --rpc-url base_sepolia   # and unichain_sepolia, lasna: all must be 0

pnpm scenario                                                       # 3-solver demo with explorer links
forge script script/Scenario.s.sol --sig "openOrder()" --rpc-url base_sepolia --broadcast   # the same scenario from Foundry:
forge script script/Scenario.s.sol --sig "reserveAndFill(bytes32)" <orderId> --rpc-url unichain_sepolia --broadcast
node --env-file=.env bench/latency.ts --drive --fills 100 --min-funds 6   # latency + exact cost (needs about 6 lREACT in the reactive contract)
node --env-file=.env bench/measure-costs.ts --from <block> --to <block>   # exact cost of any block range
node --env-file=.env bench/lasna-txs.ts --from <block> --to <block>       # every reactive tx in a range, with its trigger
node --env-file=.env bench/protections-check.ts                     # the audit fixes, on the deployed contracts
DEPLOY_DIR=deployments/drillA node --env-file=.env bench/recovery-drill.ts --mode lasna-debt     # drill A (reactive funded with about 0.12 lREACT)
DEPLOY_DIR=deployments/drillB node --env-file=.env bench/recovery-drill.ts --mode origin-debt --fills 6 --window 200   # drill B (give the reactive contract at least 1 lREACT)
DEPLOY_DIR=deployments/drillA node --env-file=.env bench/verify-order.ts --order <orderId>
python3 -m http.server                                              # then open http://localhost:8000/web/
```

## Trust model and scope

**Trust model.** Unichain is the authority on fills. Base keeps its own books and caps whatever Lasna asks for (`released + refunded <= deposited`, one payout per `fillKey`, one refund per order), so a faulty or malicious reactive contract can mis-direct payouts within an order's escrow but can never pay out more than was deposited, and the invariant suite checks exactly that against a rogue reactive contract. Lasna itself cannot independently prove a fill happened on Unichain; it trusts the authenticated `Filled` events from the exact settler address it is subscribed to.

**Economics.** `OrderOpened` is permissionless, and every order costs the reactive contract about 0.08 lREACT in reactions (register, refund and their receipts) plus its share of cron ticks, whoever opened it. A production deployment would charge an order fee or restrict who can open orders; this buildathon version does not.

**Scope.** Built for the buildathon: MockUSDC on testnets only, up to 8 concurrent reservations per order, order amounts up to 2^128, no Permit2 or gasless orders, no DEX routing or price auction, no solver reputation, no upgradeability.
