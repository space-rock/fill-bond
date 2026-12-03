import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  http,
  keccak256,
  parseAbi,
  toBytes,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { readFileSync } from "node:fs";

export const env = (k: string): string => {
  const v = process.env[k];
  if (!v) throw new Error(`missing env var ${k}`);
  return v;
};

const mk = (id: number, name: string, rpc: string, explorer: string) =>
  defineChain({
    id,
    name,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [rpc] } },
    blockExplorers: { default: { name: "explorer", url: explorer } },
  });

export const baseChain = mk(84532, "Base Sepolia", env("BASE_SEPOLIA_RPC"), "https://sepolia.basescan.org");
export const uniChain = mk(1301, "Unichain Sepolia", env("UNICHAIN_SEPOLIA_RPC"), "https://sepolia.uniscan.xyz");

export const lasnaChain = mk(5318007, "Reactive Lasna", env("LASNA_RPC"), "https://lasna.reactscan.net");
export const SYSTEM = "0x8888888888888888888888888888888888888888" as Address;
export const BASE_PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585" as Address;

export const links = {
  base: (tx: string) => `https://sepolia.basescan.org/tx/${tx}`,
  uni: (tx: string) => `https://sepolia.uniscan.xyz/tx/${tx}`,
  lasnaContract: (a: string) => `https://lasna.reactscan.net/address/${a}`,
};

/** DEPLOY_DIR (default "deployments") lets a throwaway drill stack live beside the main one. */
export const deployDir = process.env.DEPLOY_DIR ?? "deployments";
const dep = (f: string) =>
  JSON.parse(readFileSync(new URL(`../${deployDir}/${f}.json`, import.meta.url), "utf8")) as Record<string, string>;

const b = dep("base-sepolia");
const u = dep("unichain-sepolia");
const l = dep("lasna");

export const addr = {
  baseUsdc: b.usdc as Address,
  origin: b.originSettler as Address,
  uniUsdc: u.usdc as Address,
  dest: u.destinationSettler as Address,
  reactive: l.reactive as Address,
};

export const lasnaPublic = createPublicClient({ chain: lasnaChain, pollingInterval: 500, transport: http(undefined, { retryCount: 8, retryDelay: 600 }) });
export const basePublic = createPublicClient({ chain: baseChain, pollingInterval: 250, transport: http(undefined, { batch: false, retryCount: 8, retryDelay: 600 }) });
export const uniPublic = createPublicClient({ chain: uniChain, pollingInterval: 250, transport: http(undefined, { batch: false, retryCount: 8, retryDelay: 600 }) });

export const actor = (pkEnv: string) => {
  const account = privateKeyToAccount(env(pkEnv) as Hex);
  return {
    account,
    base: createWalletClient({ account, chain: baseChain, transport: http(undefined, { retryCount: 8, retryDelay: 600 }) }),
    uni: createWalletClient({ account, chain: uniChain, transport: http(undefined, { retryCount: 8, retryDelay: 600 }) }),
    lasna: createWalletClient({ account, chain: lasnaChain, transport: http(undefined, { retryCount: 8, retryDelay: 600 }) }),
  };
};

export const erc20Abi = parseAbi([
  "function approve(address spender, uint256 amount) returns (bool)",
  "function balanceOf(address) view returns (uint256)",
  "function mint(address to, uint256 amount)",
]);

export const originAbi = parseAbi([
  "function open((address user,address inputToken,uint256 inputAmount,address outputToken,uint256 outputAmount,address recipient,uint32 fillDeadline,uint256 nonce) o) returns (bytes32 orderId)",
  "event OrderOpened(bytes32 indexed orderId, address indexed user, uint256 inputAmount, uint256 outputAmount, address recipient, address outputToken, uint32 fillDeadline)",
  "event Released(bytes32 indexed orderId, bytes32 indexed fillKey, address indexed solverRepay, uint256 amount)",
  "event Refunded(bytes32 indexed orderId, address indexed user, uint256 amount)",
]);

export const destAbi = parseAbi([
  "function reserve(bytes32 orderId, uint256 amount)",
  "function fill(bytes32 orderId, uint256 amount, address repayOnOrigin)",
  "event OrderRegistered(bytes32 indexed orderId, address recipient, address outputToken, uint256 outputAmount, uint32 fillDeadline)",
  "event Reserved(bytes32 indexed orderId, address indexed solver, uint256 amount, uint256 bond, uint32 expiry)",
  "event Filled(bytes32 indexed orderId, address indexed solver, uint256 amount, address repayOnOrigin, uint256 fillSeq)",
  "event Slashed(bytes32 indexed orderId, address indexed solver, uint256 amount)",
  "event OrderClosed(bytes32 indexed orderId, uint256 filledTotal, uint256 fillCount, uint256 slashedTotal)",
]);

export { fillKeyOf } from "./fillkey.ts";

export const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

export type Seen<T> = { log: T; seenAtMs: number };

/** Poll getLogs every `pollMs` until `pick` returns a match. Returns the log and the wall-clock time it was first seen. */
export async function waitFor<T>(
  fetch: () => Promise<T[]>,
  pick: (logs: T[]) => T | undefined,
  timeoutMs: number,
  pollMs = 250,
): Promise<Seen<T>> {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    const hit = pick(await fetch());
    if (hit) return { log: hit, seenAtMs: Date.now() };
    await sleep(pollMs);
  }
  throw new Error(`timed out after ${timeoutMs} ms`);
}

export const pct = (sorted: number[], p: number): number =>
  sorted.length === 0 ? NaN : sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)];

/** Public RPCs are load balanced: a node may not have seen our previous tx yet and fail gas estimation with a stale revert. Retry briefly. */
export async function retry<T>(fn: () => Promise<T>, tries = 10, delayMs = 1500): Promise<T> {
  let last: unknown;
  for (let i = 0; i < tries; i++) {
    try {
      return await fn();
    } catch (e) {
      last = e;
      await sleep(delayMs * Math.min(2 ** i, 8)); // 1.5 s, 3 s, 6 s, then 12 s: rides out short RPC / network blips
    }
  }
  throw last;
}

/** Public RPCs cap eth_getLogs ranges (sepolia.base.org: 200 blocks). Returns a fetcher that scans forward from a cursor in
 *  <=190-block chunks and accumulates matches, so repeated polling stays cheap and never exceeds the cap. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export function scan(client: any, params: { address: Address; abi: any; eventName: string; args?: any; fromBlock: bigint }) {
  let cursor = params.fromBlock;
  const acc: any[] = [];
  return async (): Promise<any[]> => {
    const head: bigint = await client.getBlockNumber();
    while (cursor <= head) {
      const to = cursor + 190n < head ? cursor + 190n : head;
      const logs = await client.getContractEvents({ ...params, fromBlock: cursor, toBlock: to });
      acc.push(...logs);
      cursor = to + 1n;
    }
    return acc;
  };
}

export const reactiveAbi = parseAbi([
  "function unackedCount() view returns (uint256)",
  "function stuckOrders() view returns (uint256)",
  "function awaitingClose() view returns (uint256)",
  "function cronOn() view returns (bool)",
  "event ReplayRequested(bytes32 indexed orderId, uint256 fromSeq, uint8 attempt)",
  "event CallbackRetried(bytes32 indexed key, uint8 attempt)",
]);

export const payableAbi = parseAbi([
  "function debt(address) view returns (uint256)",
  "function reserves(address) view returns (uint256)",
  "function depositTo(address) payable",
  "function coverDebt()",
]);

/** lREACT the reactive contract can still spend: reserves held by the system contract plus its own balance. */
export async function reactiveFunds(reactive: Address = addr.reactive): Promise<bigint> {
  const [reserves, balance] = await Promise.all([
    lasnaPublic.readContract({ address: SYSTEM, abi: payableAbi, functionName: "reserves", args: [reactive] }),
    lasnaPublic.getBalance({ address: reactive }),
  ]);
  return reserves + balance;
}

export const fmtReact = (wei: bigint) => (Number(wei) / 1e18).toFixed(4);
