// Full-loop latency harness.
//   node --env-file=.env bench/latency.ts --drive [--fills 100] [--l1-samples 5]
// Drives fills with solver A on one long-deadline order, and for each fill measures the wall-clock gap between
//   Filled seen on Unichain  ->  matching Released seen on Base      (L2, headline)
// plus OrderOpened -> OrderRegistered (L1). Wall-clock deltas are the headline: Unichain block timestamps are 1 s granular.
import { parseEther, parseUnits, type Hex } from "viem";
import {
  actor, addr, basePublic, uniPublic, originAbi, destAbi, erc20Abi, fillKeyOf, sleep, pct, retry, scan, reactiveFunds, fmtReact, lasnaPublic, SYSTEM, payableAbi,
} from "./common.ts";
import { measureCosts, printCosts } from "./measure-costs.ts";
import { writeFileSync } from "node:fs";

const arg = (n: string, d: number) => { const i = process.argv.indexOf(n); return i >= 0 ? Number(process.argv[i + 1]) : d; };
const N = arg("--fills", 100);
const L1_SAMPLES = arg("--l1-samples", 5);
const WINDOW_SECS = arg("--window", N * 7 + 120); // cron is billed per tick while the order is open: keep it just above the run time
const PER_RESERVATION = 5; // fills per reservation; keeps all fills inside the 30 s reservation window
const GAP_MS = 2500;
const POLL_MS = 250; // public RPCs rate-limit (429) well below 10 req/s per IP
const UNIT = parseUnits("1", 6);

const user = actor("USER_PK");
const solver = actor("SOLVER_A_PK");
const deployer = actor("DEPLOYER_PK");
let toppedUp = 0n; // lREACT we added mid-run, so the spend calculation stays exact

/** A reactive contract that runs dry drops events and ruins the run, so keep it funded from the deployer. */
async function ensureFunds(floor = 0.6, amount = "0.5") {
  const f = await reactiveFunds();
  if (f >= BigInt(Math.round(floor * 1e18))) return;
  const hash = await deployer.lasna.writeContract({ address: SYSTEM, abi: payableAbi, functionName: "depositTo", args: [addr.reactive], value: parseEther(amount) });
  await lasnaPublic.waitForTransactionReceipt({ hash });
  toppedUp += parseEther(amount);
  console.log(`\n  topped up reactive by ${amount} lREACT (funds were ${fmtReact(f)}) ${hash}`);
}

type Row = { i: number; filledSeenMs: number; releasedSeenMs: number; deltaMs: number; uniBlockTs: number; baseBlockTs: number; filledTx: Hex; releasedTx: Hex };

async function openOrder(inAmt: bigint, outAmt: bigint, windowSecs: number) {
  const baseBlock = await basePublic.getBlockNumber();
  const uniBlock = await uniPublic.getBlockNumber();
  const now = Number((await uniPublic.getBlock()).timestamp);
  const hash = await user.base.writeContract({
    address: addr.origin, abi: originAbi, functionName: "open",
    args: [{
      user: user.account.address, inputToken: addr.baseUsdc, inputAmount: inAmt, outputToken: addr.uniUsdc,
      outputAmount: outAmt, recipient: user.account.address, fillDeadline: now + windowSecs, nonce: BigInt(Date.now()) * 1000n + BigInt(Math.floor(Math.random() * 1000)),
    }],
  });
  const sentAt = Date.now();
  await basePublic.waitForTransactionReceipt({ hash });
  const logs = await basePublic.getContractEvents({ address: addr.origin, abi: originAbi, eventName: "OrderOpened", fromBlock: baseBlock });
  const orderId = logs.find((l) => l.transactionHash === hash)!.args.orderId as Hex;
  return { orderId, sentAt, baseBlock, uniBlock };
}

async function waitRegistered(orderId: Hex, fromBlock: bigint): Promise<number> {
  const fetch = scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "OrderRegistered", args: { orderId }, fromBlock });
  for (let t = Date.now(); Date.now() - t < 120_000; ) {
    try { if ((await fetch()).length) return Date.now(); } catch { await sleep(1000); continue; }
    await sleep(POLL_MS);
  }
  throw new Error("register timeout");
}

async function main() {
  if (!process.argv.includes("--drive")) { console.log("pass --drive to run the benchmark"); return; }

  // A reactive contract that runs dry drops events, which silently ruins a latency run. Refuse to start underfunded.
  const MIN_FUNDS = arg("--min-funds", 6);
  const fundsBefore = await reactiveFunds();
  if (fundsBefore < BigInt(Math.round(MIN_FUNDS * 1e18))) throw new Error(`reactive has ${fmtReact(fundsBefore)} lREACT, need >= ${MIN_FUNDS}: fund it first (depositTo)`);
  const lasnaFrom = Number(await lasnaPublic.getBlockNumber());
  console.log(`reactive funds before: ${fmtReact(fundsBefore)} lREACT`);

  // approvals
  await user.base.writeContract({ address: addr.baseUsdc, abi: erc20Abi, functionName: "approve", args: [addr.origin, 2n ** 255n] }).then((h) => retry(() => basePublic.waitForTransactionReceipt({ hash: h })));
  await solver.uni.writeContract({ address: addr.uniUsdc, abi: erc20Abi, functionName: "approve", args: [addr.dest, 2n ** 255n] }).then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));

  // ---- L1 samples
  const l1: number[] = [];
  for (let k = 0; k < L1_SAMPLES; k++) {
    const o = await openOrder(parseUnits("1.01", 6), UNIT, 90); // short window: cron is billed while an order awaits close
    l1.push((await waitRegistered(o.orderId, o.uniBlock)) - o.sentAt);
    console.log(`L1 sample ${k + 1}/${L1_SAMPLES}: ${l1[l1.length - 1]} ms`);
  }

  // ---- main order: N fills of 1 USDC each, ratio 1.01
  const out = UNIT * BigInt(N + 10);
  const inn = (out * 101n) / 100n;
  const main_ = await openOrder(inn, out, WINDOW_SECS);
  await waitRegistered(main_.orderId, main_.uniBlock);
  const orderId = main_.orderId;
  const baseFrom = await basePublic.getBlockNumber();
  console.log(`order ${orderId} registered; driving ${N} fills`);

  const filled = new Map<Hex, { tx: Hex; seenMs: number; uniBlock: bigint }>(); // fillKey -> info
  const released = new Map<Hex, { tx: Hex; seenMs: number; baseBlock: bigint }>();

  // 100 ms pollers on both chains
  let stop = false;
  let uniCursor = await uniPublic.getBlockNumber();
  let baseCursor = baseFrom;
  const pollUni = (async () => {
    while (!stop) {
      try {
      const head = await uniPublic.getBlockNumber();
      if (head >= uniCursor) {
        const logs = await uniPublic.getContractEvents({ address: addr.dest, abi: destAbi, eventName: "Filled", args: { orderId }, fromBlock: uniCursor, toBlock: head });
        const t = Date.now();
        for (const l of logs) {
          const key = fillKeyOf(orderId, l.args.fillSeq as bigint);
          if (!filled.has(key)) filled.set(key, { tx: l.transactionHash!, seenMs: t, uniBlock: l.blockNumber! });
        }
        uniCursor = head;
      }
      } catch { await sleep(1000); continue; } // 429 / transient: back off, keep cursor, retry
      await sleep(POLL_MS);
    }
  })();
  const pollBase = (async () => {
    while (!stop) {
      try {
      const head = await basePublic.getBlockNumber();
      if (head >= baseCursor) {
        const logs = await basePublic.getContractEvents({ address: addr.origin, abi: originAbi, eventName: "Released", args: { orderId }, fromBlock: baseCursor, toBlock: head });
        const t = Date.now();
        for (const l of logs) {
          const key = l.args.fillKey as Hex;
          if (!released.has(key)) released.set(key, { tx: l.transactionHash!, seenMs: t, baseBlock: l.blockNumber! });
        }
        baseCursor = head;
      }
      } catch { await sleep(1000); continue; } // 429 / transient: back off, keep cursor, retry
      await sleep(POLL_MS);
    }
  })();

  // drive fills
  const confirmedAt = new Map<Hex, number>(); // fill tx hash -> wall clock when its receipt came back
  let done = 0;
  while (done < N) {
    const batch = Math.min(PER_RESERVATION, N - done);
    const r = await retry(() => solver.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "reserve", args: [orderId, UNIT * BigInt(batch)] }));
    await uniPublic.waitForTransactionReceipt({ hash: r });
    for (let j = 0; j < batch; j++) {
      const h = await retry(() => solver.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "fill", args: [orderId, UNIT, solver.account.address] }));
      await uniPublic.waitForTransactionReceipt({ hash: h });
      confirmedAt.set(h, Date.now());
      done++;
      if (done % 5 === 0) await ensureFunds();
      process.stdout.write(`\rfills sent: ${done}/${N}`);
      await sleep(GAP_MS);
    }
  }
  console.log();

  // wait for all Released (up to 2 min after the last fill)
  for (let t = Date.now(); released.size < filled.size && Date.now() - t < 120_000; ) await sleep(200);
  stop = true;
  await Promise.all([pollUni, pollBase]);

  // ---- assemble rows
  const tsCache = new Map<string, number>();
  const ts = async (client: typeof basePublic, n: bigint) => {
    const k = `${client.chain.id}:${n}`;
    if (!tsCache.has(k)) tsCache.set(k, Number((await client.getBlock({ blockNumber: n })).timestamp));
    return tsCache.get(k)!;
  };
  const rows: Row[] = [];
  let i = 0;
  for (const [key, f] of filled) {
    const r = released.get(key);
    if (!r) continue;
    rows.push({
      i: ++i, filledSeenMs: Math.min(f.seenMs, confirmedAt.get(f.tx) ?? f.seenMs), releasedSeenMs: r.seenMs,
      deltaMs: r.seenMs - Math.min(f.seenMs, confirmedAt.get(f.tx) ?? f.seenMs),
      uniBlockTs: await ts(uniPublic, f.uniBlock), baseBlockTs: await ts(basePublic, r.baseBlock), filledTx: f.tx, releasedTx: r.tx,
    });
  }

  const csv = ["i,filled_seen_ms,released_seen_ms,delta_ms,uni_block_ts,base_block_ts,filled_tx,released_tx",
    ...rows.map((r) => [r.i, r.filledSeenMs, r.releasedSeenMs, r.deltaMs, r.uniBlockTs, r.baseBlockTs, r.filledTx, r.releasedTx].join(","))].join("\n");
  writeFileSync(new URL("./results.csv", import.meta.url), csv);

  const d = rows.map((r) => r.deltaMs).sort((a, b) => a - b);
  const l1s = [...l1].sort((a, b) => a - b);
  const sec = (ms: number) => (ms / 1000).toFixed(2) + " s";
  console.log(`\nL2 Filled(Unichain) -> Released(Base): n=${d.length}/${N}`);
  console.log(`  p50 ${sec(pct(d, 50))}  p95 ${sec(pct(d, 95))}  p99 ${sec(pct(d, 99))}  max ${sec(d[d.length - 1])}`);
  console.log(`L1 OrderOpened(Base) -> OrderRegistered(Unichain): n=${l1s.length}`);
  console.log(`  p50 ${sec(pct(l1s, 50))}  max ${sec(l1s[l1s.length - 1])}`);

  // Illustrative steady-flow model (Little's law): capital waiting = daily volume * wait / 86400 s.
  const vol = 100_000, bridge = 600, p50 = pct(d, 50) / 1000;
  console.log(`\nIllustrative steady-flow model @ $${vol}/day:`);
  console.log(`  solver capital tied up, FillBond (p50 ${p50.toFixed(2)} s): $${((vol * p50) / 86400).toFixed(2)}`);
  console.log(`  solver capital tied up, 10-min bridge baseline:      $${((vol * bridge) / 86400).toFixed(2)}`);
  console.log(`  reduction: ${(bridge / p50).toFixed(0)}x`);
  console.log("\nresults written to bench/results.csv");

  // ---- let the order settle (close + refund), then measure exactly what the whole order cost in lREACT
  const closedAbi = [{ type: "function", name: "closedOut", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "bool" }] }] as const;
  console.log("waiting for the order to close and refund...");
  for (let t = Date.now(); Date.now() - t < (WINDOW_SECS + 240) * 1000; await sleep(5000)) {
    const closed = await basePublic.readContract({ address: addr.origin, abi: closedAbi, functionName: "closedOut", args: [orderId] }).catch(() => false);
    if (closed) break;
  }
  const fundsAfter = await reactiveFunds();
  const lasnaTo = Number(await lasnaPublic.getBlockNumber());
  const report = await measureCosts(lasnaFrom, lasnaTo, "bench");
  printCosts(report);
  writeFileSync(new URL("./costs-bench.json", import.meta.url), JSON.stringify(report, null, 2));
  const charged = Number(fundsBefore + toppedUp - fundsAfter) / 1e18;
  const surcharge = (charged - report.totalLreact) / report.totalTxs;
  console.log(`\nreactive funds after: ${fmtReact(fundsAfter)} lREACT (top-ups during run: ${fmtReact(toppedUp)})`);
  console.log(`charged to the contract (reserves+balance delta): ${charged.toFixed(4)} lREACT over ${report.totalTxs} reactions`);
  console.log(`tx gas cost per receipts:                          ${report.totalLreact.toFixed(4)} lREACT`);
  console.log(`=> fixed surcharge per reaction (fee = price x (gasUsed + K), K=100k): ${surcharge.toFixed(5)} lREACT`);
  console.log("kind".padEnd(26), "avg charged lREACT");
  for (const x of report.rows) console.log(x.kind.padEnd(26), (x.avgLreact + surcharge).toFixed(5));
  writeFileSync(new URL("./costs-bench.json", import.meta.url), JSON.stringify({ ...report, chargedLreact: charged, surchargePerReaction: surcharge, toppedUp: Number(toppedUp) / 1e18 }, null, 2));
  console.log(`per fill, all-in (fills + L1 samples + cron + close + refund), as charged: ${(charged / N).toFixed(4)} lREACT`);
}

main().catch((e) => { console.error(e); process.exit(1); });
