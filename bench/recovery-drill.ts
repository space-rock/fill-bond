// Live recovery drill. Run against a THROWAWAY stack (DEPLOY_DIR=deployments/drillA or drillB), never the main one.
//
//   --mode lasna-debt   Deploy the stack with a nearly empty reactive contract. It runs out of lREACT mid-order, goes
//                       into debt and silently drops events. After the deadline the order is stuck (nothing closes
//                       it, fills are unpaid). We then fund the reactive contract and watch it heal itself:
//                       Cron10 resumes, close() is retried, missing fills are replayed, solvers are paid, user refunded.
//   --mode origin-debt  Deploy with the Origin settler unfunded. Its callbacks start reverting (InDebt), so Base never
//                       emits receipts. We then fund it + coverDebt() and watch the ack/retry loop deliver everything.
//
//   DEPLOY_DIR=deployments/drillA node --env-file=.env bench/recovery-drill.ts --mode lasna-debt
import { parseEther, parseUnits, type Hex } from "viem";
import {
  actor, addr, basePublic, uniPublic, lasnaPublic, originAbi, destAbi, erc20Abi, reactiveAbi, payableAbi,
  SYSTEM, BASE_PROXY, links, retry, scan, sleep, waitFor, deployDir, reactiveFunds, fmtReact,
} from "./common.ts";
import { appendFileSync, writeFileSync } from "node:fs";

const arg = (n: string, d: string) => { const i = process.argv.indexOf(n); return i >= 0 ? process.argv[i + 1] : d; };
const MODE = arg("--mode", "lasna-debt");
const FILLS = Number(arg("--fills", "14"));
const WINDOW = Number(arg("--window", "300"));
const U = (n: number | string) => parseUnits(String(n), 6);
const log: Record<string, unknown> = { mode: MODE, deployDir, reactive: addr.reactive, origin: addr.origin, dest: addr.dest };
const LOG = new URL(`./drill-${MODE}-${deployDir.split("/").pop()}.log`, import.meta.url);
writeFileSync(LOG, `# recovery drill ${MODE} on ${deployDir} started ${new Date().toISOString()}\n`);
// Every line goes to a file as well as the terminal, so evidence is never lost to a piped/truncated console.
const say = (k: string, v: unknown) => {
  log[k] = v;
  const line = `${new Date().toISOString().slice(11, 19)}  ${k.padEnd(36)} ${typeof v === "bigint" ? v.toString() : v}`;
  console.log(line);
  appendFileSync(LOG, line + "\n");
};

const user = actor("USER_PK");
const solver = actor("SOLVER_A_PK");
const deployer = actor("DEPLOYER_PK");

const booksAbi = [
  { type: "function", name: "deposited", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "released", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "refunded", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "closedOut", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "bool" }] },
] as const;
/** Base's own books are the truth. Released *events* can exceed fills: a retried release re-emits its receipt by design. */
const books = async (orderId: Hex) => {
  const read = (fn: "deposited" | "released" | "refunded") => basePublic.readContract({ address: addr.origin, abi: booksAbi, functionName: fn, args: [orderId] });
  const [deposited, released, refunded, closed] = await Promise.all([
    read("deposited"), read("released"), read("refunded"),
    basePublic.readContract({ address: addr.origin, abi: booksAbi, functionName: "closedOut", args: [orderId] }),
  ]);
  return { deposited, released, refunded, closed };
};
const funds = () => reactiveFunds();
const lasnaDebt = () => lasnaPublic.readContract({ address: SYSTEM, abi: payableAbi, functionName: "debt", args: [addr.reactive] });
const originDebt = () => basePublic.readContract({ address: BASE_PROXY, abi: payableAbi, functionName: "debt", args: [addr.origin] });

async function main() {
  const baseFrom = await basePublic.getBlockNumber();
  const uniFrom = await uniPublic.getBlockNumber();
  const now = Number((await uniPublic.getBlock()).timestamp);
  const deadline = now + WINDOW;
  const out = U(FILLS), inn = (out * 101n) / 100n;

  await user.base.writeContract({ address: addr.baseUsdc, abi: erc20Abi, functionName: "approve", args: [addr.origin, 2n ** 255n] }).then((h) => retry(() => basePublic.waitForTransactionReceipt({ hash: h })));
  await solver.uni.writeContract({ address: addr.uniUsdc, abi: erc20Abi, functionName: "approve", args: [addr.dest, 2n ** 255n] }).then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));

  const openTx = await retry(() => user.base.writeContract({
    address: addr.origin, abi: originAbi, functionName: "open",
    args: [{ user: user.account.address, inputToken: addr.baseUsdc, inputAmount: inn, outputToken: addr.uniUsdc, outputAmount: out, recipient: user.account.address, fillDeadline: deadline, nonce: BigInt(Date.now()) }],
  }));
  await basePublic.waitForTransactionReceipt({ hash: openTx });
  const opened = (await basePublic.getContractEvents({ address: addr.origin, abi: originAbi, eventName: "OrderOpened", fromBlock: baseFrom })).find((l) => l.transactionHash === openTx)!;
  const orderId = opened.args.orderId as Hex;
  say("orderId", orderId);
  say("open (Base)", links.base(openTx));
  await waitFor(scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "OrderRegistered", args: { orderId }, fromBlock: uniFrom }), (l) => l[0], 180_000);
  say("registered on Unichain", true);
  say("reactive funds at start (lREACT)", fmtReact(await funds()));

  // ---- drive fills; watch the failure mode develop
  let firstDebtAt: number | null = null;
  let done = 0;
  while (done < FILLS) {
    const batch = Math.min(4, FILLS - done);
    await retry(() => solver.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "reserve", args: [orderId, U(batch)] })).then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));
    for (let j = 0; j < batch; j++) {
      await retry(() => solver.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "fill", args: [orderId, U(1), solver.account.address] })).then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));
      done++;
      const d = await lasnaDebt();
      if (d > 0n && firstDebtAt === null) { firstDebtAt = done; say("reactive went into debt after fill #", done); say("reactive debt (wei)", d); }
      process.stdout.write(`\rfills: ${done}/${FILLS}  reactive debt: ${d}   `);
      await sleep(2000);
    }
  }
  console.log();

  // ---- give the loops time to act, then show what actually happened
  await sleep(25_000);
  const bNow = await books(orderId);
  say("fills made on Unichain", FILLS);
  say("repaid on Base so far (units of deposit)", `${bNow.released} of ${bNow.deposited}`);

  if (MODE === "origin-debt") {
    say("origin settler debt (wei)", await originDebt());
    say("reactive unacked callbacks", await lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "unackedCount" }));
    say("-> funding origin settler + coverDebt()", "");
    const fundTx = await deployer.base.sendTransaction({ to: addr.origin, value: parseEther(arg("--origin-fund", "0.002")) });
    await basePublic.waitForTransactionReceipt({ hash: fundTx });
    const cdTx = await retry(() => deployer.base.writeContract({ address: addr.origin, abi: payableAbi, functionName: "coverDebt" }));
    await basePublic.waitForTransactionReceipt({ hash: cdTx });
    say("fund origin (Base)", links.base(fundTx));
    say("coverDebt (Base)", links.base(cdTx));
    say("origin settler debt after (wei)", await originDebt());
  } else {
    // wait out the deadline: nothing closes the order because the reactive contract is receiving nothing
    const wait = Math.max(0, deadline - Math.floor(Date.now() / 1000)) + 60;
    console.log(`waiting ${wait}s past the deadline to show the order is stuck...`);
    await sleep(wait * 1000);
    const closedOutStuck = await basePublic.readContract({ address: addr.origin, abi: [{ type: "function", name: "closedOut", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "bool" }] }], functionName: "closedOut", args: [orderId] });
    const stuckBooks = await books(orderId);
    say("STUCK: order closed out on Base?", closedOutStuck);
    say("STUCK: repaid on Base", `${stuckBooks.released} of ${stuckBooks.deposited}, refunded ${stuckBooks.refunded}`);
    say("STUCK: reactive debt (wei)", await lasnaDebt());
    say("-> depositTo(reactive) on Lasna", "");
    const dep = await retry(() => deployer.lasna.writeContract({ address: SYSTEM, abi: payableAbi, functionName: "depositTo", args: [addr.reactive], value: parseEther(arg("--fund", "1")) }));
    await lasnaPublic.waitForTransactionReceipt({ hash: dep });
    say("fund reactive (Lasna)", `${links.lasnaContract(addr.reactive)}  tx ${dep}`);
    say("reactive debt after funding (wei)", await lasnaDebt());
  }

  // ---- watch it heal (judged on Base's own books, not on event counts)
  const t0 = Date.now();
  let healed = false;
  while (Date.now() - t0 < 900_000) {
    const k = await books(orderId);
    process.stdout.write(`\rhealing: released ${k.released} refunded ${k.refunded} of ${k.deposited}  closedOut ${k.closed}  (+${Math.round((Date.now() - t0) / 1000)}s)   `);
    if (k.closed && k.released + k.refunded === k.deposited) { healed = true; break; }
    await sleep(3000);
  }
  console.log();
  const fin = await books(orderId);
  say("HEALED", healed);
  say("healing took after funding (s)", Math.round((Date.now() - t0) / 1000));
  say("Base books: deposited", fin.deposited);
  say("Base books: released", fin.released);
  say("Base books: refunded", fin.refunded);
  say("released + refunded == deposited", fin.released + fin.refunded === fin.deposited);
  say("closedOut", fin.closed);
  const receipts = await scan(basePublic, { address: addr.origin, abi: originAbi, eventName: "Released", args: { orderId }, fromBlock: baseFrom })();
  say("Released receipts emitted (>= fills: retries re-emit)", receipts.length);
  const refunds = await scan(basePublic, { address: addr.origin, abi: originAbi, eventName: "Refunded", args: { orderId }, fromBlock: baseFrom })();
  if (refunds[0]) say("refund (Base)", links.base(refunds[0].transactionHash));
  const lasnaHead = await lasnaPublic.getBlockNumber();
  const lasnaEvents = async (eventName: "ReplayRequested" | "CallbackRetried") =>
    (await lasnaPublic.getContractEvents({ address: addr.reactive, abi: reactiveAbi, eventName, fromBlock: lasnaHead - 4500n, toBlock: lasnaHead }).catch(() => [])).length;
  say("replay requests (Lasna)", await lasnaEvents("ReplayRequested"));
  say("callback retries (Lasna)", await lasnaEvents("CallbackRetried"));
  say("reactive unacked / stuck / cronOn", [
    await lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "unackedCount" }),
    await lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "stuckOrders" }),
    await lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "cronOn" }),
  ].join(" / "));
  say("reactive funds at end (lREACT)", fmtReact(await funds()));

  writeFileSync(new URL(`./drill-${MODE}.json`, import.meta.url), JSON.stringify(log, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2));
}

main().catch((e) => { console.error(e); process.exit(1); });
