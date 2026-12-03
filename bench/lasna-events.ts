// Lists the FillBondReactive events (CloseRequested, ReplayRequested, CallbackRetried, CronModeChanged, *Abandoned) a reactive contract
// emitted in a Lasna block range, with the transaction that emitted each: the evidence behind the drills' "heal" steps.
//   DEPLOY_DIR=deployments/drillA node --env-file=.env bench/lasna-events.ts --from <block> [--to <block>]
import { lasnaPublic, addr } from "./common.ts";

const arg = (n: string) => { const i = process.argv.indexOf(n); return i >= 0 ? process.argv[i + 1] : undefined; };
const head = Number(await lasnaPublic.getBlockNumber());
const from = Number(arg("--from")), to = Number(arg("--to") ?? head);
if (!from) { console.error("usage: --from <block> [--to <block>]"); process.exit(1); }
const NAMES: Record<string, string> = {};
const { keccak256, toBytes } = await import("viem");
for (const s of ["CloseRequested(bytes32,uint8)", "ReplayRequested(bytes32,uint256,uint8)", "CallbackRetried(bytes32,uint8)", "CronModeChanged(uint8)"]) NAMES[keccak256(toBytes(s))] = s.split("(")[0];
const rows: string[] = [];
for (let a = from; a <= to; a += 1500) {
  const logs = await lasnaPublic.request({ method: "eth_getLogs", params: [{ address: addr.reactive, fromBlock: `0x${a.toString(16)}`, toBlock: `0x${Math.min(a + 1499, to).toString(16)}` }] } as never) as { topics: string[]; blockNumber: string; transactionHash: string }[];
  for (const l of logs) rows.push(`${parseInt(l.blockNumber, 16)}\t${NAMES[l.topics[0]] ?? l.topics[0].slice(0, 10)}\t${l.transactionHash}`);
}
console.log(rows.join("\n"));
