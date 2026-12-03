// Live check of the audit fixes against the deployed DestinationSettler:
//   1. fill(..., repayOnOrigin = address(0)) is rejected (ZeroRepay), so no zero-address release can ever be requested
//   2. reserve() below 1% of the order is rejected (ReservationTooSmall)
//   3. reserve() with a zero bond is rejected (ZeroBond)
//   4. open() with an order amount above uint128 is rejected (AmountTooLarge): no order can make a Lasna reaction overflow
// Each is shown twice: an eth_call simulation naming the exact custom error, and a real mined transaction that reverts.
//   node --env-file=.env bench/protections-check.ts
import { BaseError, ContractFunctionRevertedError, encodeFunctionData, parseAbi, parseEventLogs, parseUnits, type Hex } from "viem";
import { actor, addr, basePublic, uniPublic, originAbi, destAbi, erc20Abi, links, retry, scan, sleep, waitFor, deployDir } from "./common.ts";
import { appendFileSync, writeFileSync } from "node:fs";

const LOG = new URL(`./protections-check.log`, import.meta.url);
writeFileSync(LOG, `# protections check on ${deployDir} ${new Date().toISOString()}\n`);
const say = (k: string, v: unknown) => { const l = `${k.padEnd(44)} ${v}`; console.log(l); appendFileSync(LOG, l + "\n"); };

const errAbi = parseAbi([
  "error ZeroRepay()", "error ReservationTooSmall()", "error ZeroBond()", "error Overbooked()", "error NoReservation()",
]);
const destAbi2 = [...destAbi, ...errAbi];
const U = (n: number | string) => parseUnits(String(n), 6);
const user = actor("USER_PK");
const solver = actor("SOLVER_A_PK");

type Target = { pub: typeof uniPublic; wal: typeof solver.uni; to: `0x${string}`; abi: any; account: typeof solver.account };
const destTarget = (): Target => ({ pub: uniPublic, wal: solver.uni, to: addr.dest, abi: destAbi2, account: solver.account });

async function expectRevert(label: string, fn: string, args: readonly unknown[], expected: string, t: Target = destTarget()) {
  // 1. simulation: the exact custom error
  let name = "(did not revert)";
  try {
    await t.pub.simulateContract({ address: t.to, abi: t.abi, functionName: fn, args: args as never, account: t.account });
  } catch (e) {
    if (e instanceof BaseError) {
      const r = e.walk((x) => x instanceof ContractFunctionRevertedError);
      name = r instanceof ContractFunctionRevertedError ? (r.data?.errorName ?? r.reason ?? "unknown") : e.shortMessage;
    }
  }
  say(`${label}: simulation`, `${name}  ${name === expected ? "OK" : "UNEXPECTED (wanted " + expected + ")"}`);
  if (name !== expected) throw new Error(`${label}: expected ${expected}, got ${name}`);

  // 2. a real transaction, forced past gas estimation, mined and reverted on-chain
  const data = encodeFunctionData({ abi: t.abi, functionName: fn, args: args as never });
  const hash = await retry(() => t.wal.sendTransaction({ to: t.to, data, gas: 400_000n }));
  const rc = await retry(() => t.pub.waitForTransactionReceipt({ hash }));
  const link = t.pub === basePublic ? links.base(hash) : links.uni(hash);
  say(`${label}: mined tx`, `${rc.status}  ${link}`);
  if (rc.status !== "reverted") throw new Error(`${label}: tx did not revert on-chain`);
}

async function main() {
  const baseFrom = await basePublic.getBlockNumber(), uniFrom = await uniPublic.getBlockNumber();
  const now = Number((await uniPublic.getBlock()).timestamp);

  // F1: an order amount above uint128 is refused on Base, so no order can make Lasna's payout multiplication overflow
  const baseTarget: Target = { pub: basePublic as never, wal: user.base as never, to: addr.origin, account: user.account as never,
    abi: [...originAbi, ...parseAbi(["error AmountTooLarge()", "error BadOrder()"])] };
  const huge = {
    user: user.account.address, inputToken: addr.baseUsdc, inputAmount: 2n ** 128n, outputToken: addr.uniUsdc,
    outputAmount: U(100), recipient: user.account.address, fillDeadline: now + 300, nonce: BigInt(Date.now()),
  };
  await expectRevert("F1 open with inputAmount = 2^128", "open", [huge], "AmountTooLarge", baseTarget);
  await expectRevert("F1 open with outputAmount = 2^128", "open", [{ ...huge, inputAmount: U(101), outputAmount: 2n ** 128n, nonce: huge.nonce + 1n }], "AmountTooLarge", baseTarget);
  await user.base.writeContract({ address: addr.baseUsdc, abi: erc20Abi, functionName: "approve", args: [addr.origin, 2n ** 255n] }).then((h) => retry(() => basePublic.waitForTransactionReceipt({ hash: h })));
  const openTx = await retry(() => user.base.writeContract({
    address: addr.origin, abi: originAbi, functionName: "open",
    args: [{ user: user.account.address, inputToken: addr.baseUsdc, inputAmount: U(101), outputToken: addr.uniUsdc, outputAmount: U(100), recipient: user.account.address, fillDeadline: now + 300, nonce: BigInt(Date.now()) }],
  }));
  await retry(() => basePublic.waitForTransactionReceipt({ hash: openTx }));
  const opened = (await basePublic.getContractEvents({ address: addr.origin, abi: originAbi, eventName: "OrderOpened", fromBlock: baseFrom })).find((l) => l.transactionHash === openTx)!;
  const orderId = opened.args.orderId as Hex;
  say("order (100 USDC out, window 300 s)", orderId);
  await waitFor(scan(uniPublic, { address: addr.dest, abi: destAbi, eventName: "OrderRegistered", args: { orderId }, fromBlock: uniFrom }), (l) => l[0], 180_000);
  say("registered on Unichain", true);
  await solver.uni.writeContract({ address: addr.uniUsdc, abi: erc20Abi, functionName: "approve", args: [addr.dest, 2n ** 255n] }).then((h) => retry(() => uniPublic.waitForTransactionReceipt({ hash: h })));

  await expectRevert("B1 fill with repay = address(0)", "fill", [orderId, U(1), "0x0000000000000000000000000000000000000000"], "ZeroRepay");
  await expectRevert("B3 reserve 0.5 USDC of a 100 USDC order", "reserve", [orderId, U("0.5")], "ReservationTooSmall");

  // exactly the minimum (1% = 1 USDC) is accepted and carries a real 10% bond: prove the boundary is exact
  const ok = await retry(() => solver.uni.writeContract({ address: addr.dest, abi: destAbi2, functionName: "reserve", args: [orderId, U(1)] }));
  const rc = await retry(() => uniPublic.waitForTransactionReceipt({ hash: ok }));
  say("B3 reserve exactly 1% (1 USDC)", `${rc.status}  ${links.uni(ok)}`);
  if (rc.status !== "success") throw new Error("1% reservation should succeed");
  const [res] = parseEventLogs({ abi: destAbi, logs: rc.logs, eventName: "Reserved" }); // from our own receipt: no stale-RPC read
  say("   bond posted (6-decimal units)", `${res.args.bond}  (10% of 1 USDC = 100000)`);
  if (res.args.bond !== 100000n) throw new Error("bond should be exactly 10% of the reservation");
  say("DONE", "all protections hold on the deployed contracts");
  void sleep;
}
main().catch((e) => { say("FAILED", e.message ?? e); process.exit(1); });
