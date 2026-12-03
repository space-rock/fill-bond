// Reproducible end-state check for any order: Base's books, Unichain's fill count, and the reactive contract's health.
//   DEPLOY_DIR=deployments/drillA node --env-file=.env bench/verify-order.ts --order 0x...
import { parseAbi, type Hex } from "viem";
import { addr, basePublic, uniPublic, lasnaPublic, reactiveAbi, payableAbi, SYSTEM, reactiveFunds, fmtReact, deployDir } from "./common.ts";

const order = process.argv[process.argv.indexOf("--order") + 1] as Hex;
if (!order?.startsWith("0x")) { console.error("usage: --order 0x<orderId>"); process.exit(1); }

const originAbi = parseAbi([
  "function deposited(bytes32) view returns (uint256)", "function released(bytes32) view returns (uint256)",
  "function refunded(bytes32) view returns (uint256)", "function closedOut(bytes32) view returns (bool)",
]);
const destAbi = parseAbi(["function orders(bytes32) view returns (address,address,uint256,uint32,uint256,uint256,uint256,uint256,bool,bool)"]);
const rd = <T extends string>(fn: T) => basePublic.readContract({ address: addr.origin, abi: originAbi, functionName: fn as never, args: [order] } as never) as Promise<never>;

const [deposited, released, refunded, closedOut] = await Promise.all([rd("deposited"), rd("released"), rd("refunded"), rd("closedOut")]) as unknown as [bigint, bigint, bigint, boolean];
const o = await uniPublic.readContract({ address: addr.dest, abi: destAbi, functionName: "orders", args: [order] });
const [debt, stuck, unacked, awaiting, mode] = await Promise.all([
  lasnaPublic.readContract({ address: SYSTEM, abi: payableAbi, functionName: "debt", args: [addr.reactive] }),
  lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "stuckOrders" }),
  lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "unackedCount" }),
  lasnaPublic.readContract({ address: addr.reactive, abi: reactiveAbi, functionName: "awaitingClose" }),
  lasnaPublic.readContract({ address: addr.reactive, abi: parseAbi(["function cronMode() view returns (uint8)"]), functionName: "cronMode" }),
]);
console.log(`stack ${deployDir}  order ${order}`);
console.log(`Base      deposited ${deposited}  released ${released}  refunded ${refunded}  closedOut ${closedOut}  settled(released+refunded==deposited) ${released + refunded === deposited}`);
console.log(`Unichain  fillCount ${o[6]}  filledTotal ${o[5]}  closed ${o[9]}`);
console.log(`Lasna     debt ${debt}  stuck ${stuck}  unacked ${unacked}  awaitingClose ${awaiting}  cronMode ${mode}  funds ${fmtReact(await reactiveFunds())} lREACT`);
