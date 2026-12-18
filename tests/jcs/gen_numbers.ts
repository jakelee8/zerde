// Generates tests/jcs/numbers.txt: `<f64 bits in hex> <text>` per line, where the text is what ECMAScript's
// Number::toString writes for the number, which is what RFC 8785 §3.2.2.3 requires (a zero is `0`, whichever its sign).
//
//     bun tests/jcs/gen_numbers.ts > tests/jcs/numbers.txt
//
// The edge values come first, then 10000 bit patterns from a fixed xorshift64 stream, so that the file does not change.

const view = new DataView(new ArrayBuffer(8));

function line(bits: bigint): string {
  view.setBigUint64(0, bits);
  return `${bits.toString(16).padStart(16, "0")} ${String(view.getFloat64(0))}`;
}

function bitsOf(value: number): bigint {
  view.setFloat64(0, value);
  return view.getBigUint64(0);
}

const lines: string[] = [];
const edges: bigint[] = [
  0x0000000000000000n, // zero
  0x8000000000000000n, // negative zero
  0x0000000000000001n, // least subnormal
  0x8000000000000001n,
  0x000fffffffffffffn, // greatest subnormal
  0x0010000000000000n, // least normal
  0x7fefffffffffffffn, // greatest finite
  0xffefffffffffffffn,
];
for (let exponent = -7; exponent <= 22; exponent++) {
  const value = Number(`1e${exponent}`);
  for (const delta of [-1n, 0n, 1n]) edges.push(bitsOf(value) + delta);
}
for (const value of [9007199254740991, 9007199254740992, 9007199254740994, 2 ** 54, 2 ** 60, 2 ** 63, 2 ** 64, 0.1, 0.5, 1, 1.5, 123456789.125]) {
  edges.push(bitsOf(value), bitsOf(-value));
}
for (const bits of edges) lines.push(line(bits));

let state = 0x9e3779b97f4a7c15n;
const mask = (1n << 64n) - 1n;
function next(): bigint {
  state ^= (state << 13n) & mask;
  state ^= state >> 7n;
  state ^= (state << 17n) & mask;
  return state;
}
let random = 0;
while (random < 10000) {
  const bits = next();
  if (((bits >> 52n) & 0x7ffn) === 0x7ffn) continue; // NaN and infinity have no JSON text
  lines.push(line(bits));
  random++;
}
console.log(lines.join("\n"));
