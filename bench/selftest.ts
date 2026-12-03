// Offline self-test: the TypeScript fillKey must equal the Solidity one (test/CrossLang.t.sol pins the same constants).
// The last vector is a fillKey that Base Sepolia actually emitted for a live release, so the formula is pinned against
// production behaviour, not just against itself.   node bench/selftest.ts
import { fillKeyOf } from "./fillkey.ts";

const O1 = ("0x" + "00".repeat(31) + "01") as `0x${string}`;
const OA = ("0x" + "aa".repeat(32)) as `0x${string}`;
const LIVE = "0x6889844675d347ceecb2b4783b5f8b9b3e192d9c69403954e585f1d7efb90a8f" as const;
const vectors: [`0x${string}`, bigint, string][] = [
  [O1, 1n, "0xcc69885fda6bcc1a4ace058b4a62bf5e179ea78fd58a1ccd71c22cc9b688792f"],
  [OA, 7n, "0xa6b3c71c0edd5020cc35de6b2ab84650e2c6341a6be7d0aea128b79dc7aa9710"],
  [OA, 2n ** 64n, "0x757490bc0044576b426ebb36a8aa5c2f717e529e8aae5233112ec3892f31a204"],
  [LIVE, 1n, "0x805d877012cac000058dd856df81c3af10e838ebe021bfdc01f34a24d2b25dc6"], // emitted by Base in a real Released event
];
let bad = 0;
for (const [id, seq, want] of vectors) {
  const got = fillKeyOf(id, seq);
  const ok = got === want;
  if (!ok) bad++;
  console.log(`${ok ? "ok  " : "FAIL"} fillKeyOf(${id.slice(0, 10)}…, ${seq}) = ${got}`);
}
if (bad) { console.error(`${bad} vector(s) differ from the Solidity constants`); process.exit(1); }
console.log("fillKey matches the Solidity implementation on all vectors");
