// Exact, on-chain cost of every reactive transaction a FillBondReactive contract paid for in a block range.
// Reactive txs are calls to the system contract (selector 0xcebbda8d) whose first argument is the reactive address; the
// LogRecord that triggered it is in the calldata, so each reaction is classified by its event topic0. Gas and price come
// from the receipts, so nothing here is estimated.
//   node --env-file=.env bench/measure-costs.ts --from <lasnaBlock> --to <lasnaBlock> [--label name] [--reactive 0x..]
import { keccak256, toBytes, type Address } from "viem";
import { lasnaPublic, SYSTEM, addr, fmtReact } from "./common.ts";
import { writeFileSync } from "node:fs";

const TRIGGER_SELECTOR = "0xcebbda8d";
const sig = (s: string) => keccak256(toBytes(s)).slice(2).toLowerCase();
const TOPICS: Record<string, string> = {
  "cron100 tick": "b49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70",
  "cron10 tick": "04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687",
  "OrderOpened (register)": sig("OrderOpened(bytes32,address,uint256,uint256,address,address,uint32)"),
  "Filled (release)": sig("Filled(bytes32,address,uint256,address,uint256)"),
  "FillReplayed (release)": sig("FillReplayed(bytes32,uint256,address,uint256)"),
  "OrderClosed (refund)": sig("OrderClosed(bytes32,uint256,uint256,uint256)"),
  "Released (ack)": sig("Released(bytes32,bytes32,address,uint256)"),
  "Refunded (ack)": sig("Refunded(bytes32,address,uint256)"),
};

export type CostRow = { kind: string; count: number; avgGas: number; avgLreact: number; totalLreact: number };
export type CostReport = { label: string; fromBlock: number; toBlock: number; reactive: string; totalTxs: number; totalLreact: number; rows: CostRow[] };

export async function measureCosts(fromBlock: number, toBlock: number, label = "run", reactive: Address = addr.reactive): Promise<CostReport> {
  const me = reactive.toLowerCase().slice(2);
  const mine: { hash: `0x${string}`; kind: string }[] = [];
  const blocks = Array.from({ length: toBlock - fromBlock + 1 }, (_, i) => fromBlock + i);
  for (let i = 0; i < blocks.length; i += 8) {
    await Promise.all(
      blocks.slice(i, i + 8).map(async (n) => {
        const b = await lasnaPublic.getBlock({ blockNumber: BigInt(n), includeTransactions: true });
        for (const tx of b.transactions) {
          if (tx.to?.toLowerCase() !== SYSTEM.toLowerCase()) continue;
          const input = tx.input.toLowerCase();
          if (!input.startsWith(TRIGGER_SELECTOR) || input.slice(34, 74) !== me) continue; // first arg = reactive address
          const kind = Object.entries(TOPICS).find(([, t]) => input.includes(t))?.[0] ?? "other";
          mine.push({ hash: tx.hash, kind });
        }
      }),
    );
  }
  const agg = new Map<string, { n: number; gas: bigint; cost: bigint }>();
  for (let i = 0; i < mine.length; i += 8) {
    await Promise.all(
      mine.slice(i, i + 8).map(async ({ hash, kind }) => {
        const r = await lasnaPublic.getTransactionReceipt({ hash });
        const a = agg.get(kind) ?? { n: 0, gas: 0n, cost: 0n };
        a.n += 1; a.gas += r.gasUsed; a.cost += r.gasUsed * r.effectiveGasPrice;
        agg.set(kind, a);
      }),
    );
  }
  const rows: CostRow[] = [...agg.entries()].map(([kind, a]) => ({
    kind, count: a.n, avgGas: Number(a.gas) / a.n, avgLreact: Number(a.cost) / a.n / 1e18, totalLreact: Number(a.cost) / 1e18,
  })).sort((x, y) => y.totalLreact - x.totalLreact);
  const report: CostReport = { label, fromBlock, toBlock, reactive, totalTxs: mine.length, totalLreact: rows.reduce((s, r) => s + r.totalLreact, 0), rows };
  return report;
}

export function printCosts(r: CostReport) {
  console.log(`\nreactive transactions paid by ${r.reactive} in Lasna blocks ${r.fromBlock}-${r.toBlock}: ${r.totalTxs} txs, ${r.totalLreact.toFixed(4)} lREACT`);
  console.log("kind".padEnd(26), "count".padStart(6), "avg gas".padStart(9), "avg lREACT".padStart(11), "total lREACT".padStart(13));
  for (const x of r.rows) console.log(x.kind.padEnd(26), String(x.count).padStart(6), x.avgGas.toFixed(0).padStart(9), x.avgLreact.toFixed(5).padStart(11), x.totalLreact.toFixed(4).padStart(13));
}

if (process.argv[1]?.endsWith("measure-costs.ts")) {
  const arg = (n: string) => { const i = process.argv.indexOf(n); return i >= 0 ? process.argv[i + 1] : undefined; };
  const from = Number(arg("--from")), to = Number(arg("--to"));
  if (!from || !to) { console.error("usage: --from <block> --to <block> [--label x] [--reactive 0x..]"); process.exit(1); }
  const label = arg("--label") ?? "run";
  measureCosts(from, to, label, (arg("--reactive") as Address) ?? addr.reactive).then((r) => {
    printCosts(r);
    writeFileSync(new URL(`./costs-${label}.json`, import.meta.url), JSON.stringify(r, null, 2));
  }).catch((e) => { console.error(e); process.exit(1); });
}
void fmtReact;
