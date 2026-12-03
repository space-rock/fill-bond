// Lists the reactive transactions a FillBondReactive contract paid for in a Lasna block range, with the event that triggered each
// (so the README can link L1 to L4 reactions by hash instead of by inference).
//   node --env-file=.env bench/lasna-txs.ts --from <block> --to <block> [--reactive 0x..]
import { keccak256, toBytes, type Address } from "viem";
import { lasnaPublic, SYSTEM, addr } from "./common.ts";

const arg = (n: string) => { const i = process.argv.indexOf(n); return i >= 0 ? process.argv[i + 1] : undefined; };
const from = Number(arg("--from")), to = Number(arg("--to"));
if (!from || !to) { console.error("usage: --from <block> --to <block> [--reactive 0x..]"); process.exit(1); }
const me = ((arg("--reactive") as Address | undefined) ?? addr.reactive).toLowerCase().slice(2);
const sig = (s: string) => keccak256(toBytes(s)).slice(2).toLowerCase();
const TOPICS: Record<string, string> = {
  "cron100": "b49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70",
  "cron10": "04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687",
  "OrderOpened": sig("OrderOpened(bytes32,address,uint256,uint256,address,address,uint32)"),
  "Filled": sig("Filled(bytes32,address,uint256,address,uint256)"),
  "OrderClosed": sig("OrderClosed(bytes32,uint256,uint256,uint256)"),
  "Released": sig("Released(bytes32,bytes32,address,uint256)"),
  "Refunded": sig("Refunded(bytes32,address,uint256)"),
};
for (let n = from; n <= to; n += 8) {
  const rows = await Promise.all(Array.from({ length: Math.min(8, to - n + 1) }, async (_, i) => {
    const b = await lasnaPublic.getBlock({ blockNumber: BigInt(n + i), includeTransactions: true });
    return b.transactions.filter((t) => t.to?.toLowerCase() === SYSTEM.toLowerCase() && t.input.toLowerCase().startsWith("0xcebbda8d") && t.input.slice(34, 74).toLowerCase() === me)
      .map((t) => `${n + i}\t${Object.entries(TOPICS).find(([, x]) => t.input.toLowerCase().includes(x))?.[0] ?? "other"}\t${t.hash}`);
  }));
  for (const r of rows.flat()) console.log(r);
}
