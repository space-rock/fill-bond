// 3-solver demo runner. Order: 1010 in / 1000 out. A reserves 400 + fills, B reserves 350 + fills, C reserves 250 and walks away.
// Prints every tx hash (origin event -> callback) with explorer links and the measured loop latencies.
//   node --env-file=.env bench/scenario.ts
import { parseEventLogs, parseUnits, type Hex } from "viem";
import {
  actor, addr, basePublic, uniPublic, originAbi, destAbi, erc20Abi, fillKeyOf, links, waitFor, sleep, retry, scan,
} from "./common.ts";
import { writeFileSync } from "node:fs";

const U = (n: number | string) => parseUnits(String(n), 6);
const WINDOW = Number(process.env.FILL_WINDOW_SECS ?? 120);
const out: Record<string, unknown> = {};
const note = (k: string, v: unknown) => { out[k] = v; console.log(k.padEnd(28), v); };

const user = actor("USER_PK");
const A = actor("SOLVER_A_PK");
const B = actor("SOLVER_B_PK");
const C = actor("SOLVER_C_PK");

async function main() {
  // ---- L1: open on Base, wait for register on Unichain
  const baseBlock = await basePublic.getBlockNumber();
  const uniBlock = await uniPublic.getBlockNumber();
  const latest = await uniPublic.getBlock();
  const deadline = Number(latest.timestamp) + WINDOW;

  await user.base.writeContract({ address: addr.baseUsdc, abi: erc20Abi, functionName: "approve", args: [addr.origin, U(1010)] })
    .then((h) => retry(() => basePublic.waitForTransactionReceipt({ hash: h })));
  const openTx = await user.base.writeContract({
    address: addr.origin, abi: originAbi, functionName: "open",
    args: [{
      user: user.account.address, inputToken: addr.baseUsdc, inputAmount: U(1010),
      outputToken: addr.uniUsdc, outputAmount: U(1000), recipient: user.account.address,
      fillDeadline: deadline, nonce: BigInt(Date.now()),
    }],
  });
  const openedAt = Date.now();
  await basePublic.waitForTransactionReceipt({ hash: openTx });
  const [opened] = await basePublic.getContractEvents({ address: addr.origin, abi: originAbi, eventName: "OrderOpened", fromBlock: baseBlock, strict: true })
    .then((l) => l.filter((x) => x.transactionHash === openTx));
  const orderId = opened.args.orderId as Hex;
  note("orderId", orderId);
  note("L0 open (Base)", links.base(openTx));

  const reg = await waitFor(
    scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "OrderRegistered", args: { orderId }, fromBlock: uniBlock }),
    (l) => l[0], 120_000,
  );
  note("L1 register (Unichain)", links.uni(reg.log.transactionHash!));
  note("L1 latency ms", reg.seenAtMs - openedAt);

  // ---- reserve (each posts a 10% bond), then A and B fill
  const solvers = [[A, 400, "A"], [B, 350, "B"], [C, 250, "C"]] as const;
  for (const [s, amt, name] of solvers) {
    await s.uni.writeContract({ address: addr.uniUsdc, abi: erc20Abi, functionName: "approve", args: [addr.dest, 2n ** 255n] })
      .then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));
    const h = await retry(() => s.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "reserve", args: [orderId, U(amt)] }));
    await uniPublic.waitForTransactionReceipt({ hash: h });
    note(`reserve ${name} ${amt}`, links.uni(h));
  }

  const baseFrom = await basePublic.getBlockNumber();
  const fills: { name: string; amt: number; tx: Hex; seenAt: number; repay: Hex }[] = [];
  for (const [s, amt, name] of [[A, 400, "A"], [B, 350, "B"]] as const) {
    const h = await retry(() => s.uni.writeContract({ address: addr.dest, abi: destAbi, functionName: "fill", args: [orderId, U(amt), s.account.address] }));
    const seenAt = Date.now();
    await uniPublic.waitForTransactionReceipt({ hash: h });
    fills.push({ name, amt, tx: h, seenAt, repay: s.account.address });
    note(`fill ${name} ${amt}`, links.uni(h));
  }

  // ---- L2: Filled(Unichain) -> Lasna -> release(Base)
  for (const f of fills) {
    const receipt = await uniPublic.getTransactionReceipt({ hash: f.tx });
    const [filledEv] = parseEventLogs({ abi: destAbi, logs: receipt.logs, eventName: "Filled" });
    const key = fillKeyOf(orderId, filledEv.args.fillSeq);
    const rel = await waitFor(
      scan(basePublic, { address: addr.origin, abi: originAbi, eventName: "Released", args: { orderId, fillKey: key }, fromBlock: baseFrom }),
      (l) => l[0], 120_000,
    ).catch(async () => {
      // fallback: match by (orderId, solverRepay) if Lasna keyed the fill differently than we do
      return waitFor(
        scan(basePublic, { address: addr.origin, abi: originAbi, eventName: "Released", args: { orderId, solverRepay: f.repay }, fromBlock: baseFrom }),
        (l) => l[0], 60_000,
      );
    });
    note(`L2 release ${f.name} (Base)`, links.base(rel.log.transactionHash!));
    note(`L2 latency ${f.name} ms`, rel.seenAtMs - f.seenAt);
  }

  // ---- L3/L4: wait for deadline -> Cron10 -> close(Unichain) -> OrderClosed -> refund(Base)
  const waitSecs = Math.max(0, deadline - Math.floor(Date.now() / 1000)) + 5;
  console.log(`waiting ${waitSecs}s for the fill deadline...`);
  await sleep(waitSecs * 1000);

  const closed = await waitFor(
    scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "OrderClosed", args: { orderId }, fromBlock: uniBlock }),
    (l) => l[0], 180_000,
  );
  note("L3 close (Unichain)", links.uni(closed.log.transactionHash!));
  const [slash] = await scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "Slashed", args: { orderId }, fromBlock: uniBlock })();
  if (slash) note("slash C (Unichain)", `${links.uni(slash.transactionHash!)}  amount=${slash.args.amount}`);

  const refund = await waitFor(
    scan(basePublic, { address: addr.origin, abi: originAbi, eventName: "Refunded", args: { orderId }, fromBlock: baseFrom }),
    (l) => l[0], 180_000,
  );
  note("L4 refund (Base)", `${links.base(refund.log.transactionHash!)}  amount=${refund.log.args.amount}`);
  note("L4 latency ms (closed->refund)", refund.seenAtMs - closed.seenAtMs);
  note("reactive contract", links.lasnaContract(addr.reactive));

  writeFileSync(new URL("./scenario-out.json", import.meta.url), JSON.stringify(out, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2));
}

main().catch((e) => { console.error(e); process.exit(1); });
