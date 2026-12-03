import { encodeAbiParameters, keccak256, type Hex } from "viem";

/** Same key Lasna and Base use: keccak256(abi.encode(orderId, fillSeq)). Stable across replays of the same fill. */
export const fillKeyOf = (orderId: Hex, fillSeq: bigint): Hex =>
  keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [orderId, fillSeq]));
