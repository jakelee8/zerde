# JSON Canonicalization Scheme (RFC 8785)

zerde writes, makes and checks JCS text: the one JSON form of a value that RFC 8785 defines, so that a hash or a signature over it is stable. Three entry points cover the uses:

- A typed or `zerde.Value` write in canonical form, from Zig data.
- `json.canonicalize`: any JSON text in, its canonical form out. It allocates.
- `json.verifyCanonical` and `json.isCanonical`: a check that text is already canonical. It allocates nothing and keeps a fixed stack of 128 levels, so a host with no heap (a Durable Object that only verifies what a Worker canonicalized) can run it.

Scope: JSON only. Every other format keeps its behavior. A canonical write is a comptime choice, so a write that is not canonical gets no new runtime branch.

## Rules of the canonical form

| RFC 8785 rule | What zerde does |
|---|---|
| No whitespace (§3.2.1) | Every JSON writer already writes none. |
| Strings (§3.2.2.2) | The existing escaper already writes exactly JCS: `\"`, `\\`, `\b \f \n \r \t`, other bytes below 0x20 as lowercase `\u00xx`, all else as raw UTF-8. Invalid UTF-8 is `error.InvalidUtf8`. |
| Numbers (§3.2.2.3) | The ECMAScript text of the IEEE `f64`: `floatText` with `-0` written `0`. See [Numbers](#numbers). |
| Key order (§3.2.3) | Keys sort by their UTF-16 code units, at every level. See [Key order](#key-order). |
| Unique keys (I-JSON) | A repeated key is `error.DuplicateField`. |

## Numbers

JCS has one number type, the `f64`. Each number is written as the ECMAScript `Number::toString` text of its `f64` value.

- A float of type `f16`, `f32` or `f64` widens to `f64` exactly, and is written from that. An `f32` `0.1` is therefore `0.10000000149011612`.
- A float of type `f80`, `f128` or `comptime_float`, and an integer of any type, is written only when `f64` holds its value exactly. Otherwise the write is `error.InexactNumber`. A canonical write never changes a value.
  - An integer with $|v| \le 2^{53}$ takes a fast path: one compare, then the existing decimal print. Its text is the same as the `f64` text.
  - A larger integer converts to `f64` and back. If the result is equal, the integer is written as `f64` text (`2^60` is `1152921504606847000`, and `10^21` is `1e+21`).
- NaN and infinity stay `error.NonFiniteFloat`.
- The float payload of an untagged union is written as any float is, with no `.0` (`emitFloatAsFloat` writes what `emitFloat` writes). JCS cannot keep `2` and `2.0` apart. So a union with an integer and a float variant reads a canonical `2.0` back as the integer variant. The README section on untagged unions states this.
- `json.canonicalize` reads a number token as JCS does: the `f64` nearest to its text. Its one refusal follows the integer rule above. An integer token (no fraction, no exponent) whose value `f64` cannot hold exactly is `error.InexactNumber`. A token with a fraction or an exponent is rounded to the nearest `f64`, as RFC 8785 §3.2.2.3 specifies, because no finite decimal fraction such as `0.1` is exact in binary.

One function owns the number text: `canonicalNumberText(buffer, f64)` in `src/json.zig`. It returns `floatText` of the value, with a zero written `0`. Every canonical path calls it.

## Key order

RFC 8785 sorts keys by UTF-16 code units. UTF-8 byte order is code point order, and UTF-16 order differs from it in one case only: a code point from U+10000 up (UTF-8 lead byte `0xF0`–`0xF4`, a surrogate pair in UTF-16) sorts before one in U+E000–U+FFFF (lead byte `0xEE` or `0xEF`).

One comparator, `utf16Order(a, b)` in `src/json.zig`, compares two UTF-8 keys byte by byte. At the first byte that differs, it ranks a byte `0xF0`–`0xF4` between `0xED` and `0xEE`. That rule is exact:

- The two keys have the same bytes before that position, so they have the same character boundaries there.
- If both bytes are continuation bytes, both characters have the same lead byte. They are in one block of 4096 code points or fewer, which contains no surrogate, so code point order and UTF-16 order agree.
- If both bytes are lead bytes, the rank above gives the UTF-16 order of the two characters.
- A key that is a prefix of the other sorts first.

The comparator runs on ASCII at the cost of a byte compare. It has two callers:

- `meta.FieldOrder.utf16`, a new field order, sorts a struct's wire names at comptime in `typed.structFieldOrder`. A canonical write requires it (`fieldOrderPolicy` returns `.{ .default = .utf16, .required = true }`), as CBOR's deterministic write requires `.encoded_key`.
- `ValueWriter.endMap` uses it, with no length-first step, when the writer is canonical.

`verifyCanonical` compares keys in their escaped form. A canonical key escapes only bytes below 0x20, `"` and `\`, and each escape decodes to one byte. A decoding iterator feeds those bytes to the same rule.

## API

### Configuration

`json.WriteConfig` gets `canonical: bool = false`. When it is true:

- the key order is `.utf16`, and a type that asks for another order is a compile error (the existing `effectiveFieldOrder` check);
- numbers follow [Numbers](#numbers);
- `bytes` and `trusted_text` keep their meaning.

`JsonSerializer` takes the mode as a type parameter, `JsonSerializer(Config, mode)`, with `mode` one of `.plain`, `.canonical` and `.canonical_buffered`. `CborSerializer(Config, deterministic)` is the precedent. The modes differ in the memory that they may use:

| | `.canonical` | `.canonical_buffered` |
|---|---|---|
| Made by | `json.serializer(writer, cfg)` with `cfg.canonical`; `resumable.Writer` | `json.serializeCanonical` |
| Allocator | none | the caller's |
| Struct, array, scalar, union | streams | streams |
| `SortedMap` | compile error that names `json.serializeCanonical` | sorts an index of its entries by `utf16Order`, then writes them in that order |
| `json.Raw`, extras field | must already be canonical: `verifyCanonical`, else `error.NonCanonicalJson` | canonicalized into scratch memory, then written |
| Encode hook (`zerdeEncode`) | compile error that names `json.serializeCanonical` | gets a canonical encoder (see below) |

A `SortedMap` is stored in length-first order, which is not UTF-16 order, so its write needs memory for the permutation. An encode hook writes a map's keys in the order that the hook chooses, so its output must be buffered to be sorted.

### Functions

All of these are in `src/json.zig` and exported through `zerde.json`.

```zig
/// A typed write in canonical form. Allocates only for a SortedMap, an encode hook, a Raw item or an extras field.
pub fn serializeCanonical(allocator: Allocator, writer: *std.Io.Writer, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void;

/// The canonical form of one JSON text. The caller owns the result.
pub fn canonicalize(allocator: Allocator, bytes: []const u8) ![]u8;
/// `canonicalize` with the read limits of a `ReadConfig` (`max_depth`, `max_items`, `max_string_len`, `max_input_bytes`).
pub fn canonicalizeWith(allocator: Allocator, bytes: []const u8, comptime read_cfg: anytype) ![]u8;

/// Checks that `bytes` is one JSON text in canonical form. Allocates nothing.
pub fn verifyCanonical(bytes: []const u8) !void;
/// `verifyCanonical` as a bool.
pub fn isCanonical(bytes: []const u8) bool;
```

`format_cfg` of `serializeCanonical` may set `bytes` and `trusted_text`. It sets `canonical` itself.

`json.valueWriter(allocator, writer, cfg)` accepts `cfg.canonical`. A canonical value writer sorts by `utf16Order` (it ignores `sort_keys`), writes numbers by [Numbers](#numbers), and canonicalizes the text given to `writeRaw`.

The canonical encoder for a hook in `.canonical_buffered` mode keeps the method set and the guarantees of `json.Encoder`, the length checks included. It writes through a canonical `ValueWriter` on the serializer's allocator.

`zerde.value` gets `serializeJsonCanonical(allocator, writer, value)`. It writes a `Value` through a canonical `ValueWriter`. `Value.integer` is an `i128`, and follows the integer rule. `Value.bytes` follows the writer's `bytes` encoding.

The transcoder `bin/zerde-transcode.zig` gets a `--canonical` flag for JSON output. It writes the parsed `Value` with `serializeJsonCanonical`. The flag with any other output format is a usage error.

### Errors

- `error.NonCanonicalJson`: `verifyCanonical` found well-formed JSON that is not canonical, or a `.canonical` write got a `Raw` or extras item that is not.
- `error.InexactNumber`: a number that `f64` cannot hold exactly ([Numbers](#numbers)).
- A malformed text gets the errors that the JSON reader gives today (`error.UnexpectedToken`, `error.InvalidUtf8`, `error.JsonNestingTooDeep` and the rest).
- A repeated key is `error.DuplicateField`, in `canonicalize`, in a canonical write and in `verifyCanonical`. In `verifyCanonical` a repeated key also breaks the strict order, and it returns `error.DuplicateField` for it.

## `verifyCanonical`

`verifyCanonical` is one pass over the input. Its state is a fixed array of 128 levels. Each level holds the container kind, whether a member came before, and for an object the span of the previous key in the input. It reads no byte twice except a key, which it compares once with the key before it.

It accepts the text only when it is exactly what the canonical writer writes:

- one value, with no whitespace anywhere, before it or after it;
- strings in valid UTF-8, with only the escapes that the escaper writes (`\/`, an uppercase hex digit, `\u0041` and `\u000a` are refused, because the writer writes `/`, lowercase hex, `A` and `\n`);
- numbers whose text equals `canonicalNumberText` of the `f64` that `std.fmt.parseFloat` reads from them. A finite result is required. The parse uses no heap. An integer token with no leading zero, no `-0` and at most 15 digits is canonical with no parse, because $10^{15} < 2^{53}$ and its text is its own `f64` text;
- object keys in strictly rising `utf16Order`.

The string scan uses `bulk.findStringSpecial` and `bulk.validUtf8`, which the reader already uses.

## Rejected alternatives

- **Sort a `SortedMap` without memory.** A merge of its length groups needs a cursor for each distinct key length, which has no fixed bound. A selection pass costs $O(n^2)$. The caller's allocator is simpler and bounded by the map.
- **Refuse a non-canonical `Raw` or extras item in every canonical write.** That is the CBOR precedent. A Worker that reads client JSON into a struct with extras and writes it canonical would then fail on every request. The buffered mode has an allocator, so it canonicalizes. The streaming mode cannot, so it verifies.
- **Reuse the JSON deserializer for `verifyCanonical`.** It needs an allocator for its repeated-key record. The order check makes that record unnecessary, because a strictly rising order has no repeat.
- **Make `-0` canonical in `floatText`.** The plain write keeps `-0` on purpose, so that it reads back as negative zero.

## Non-goals

- `resumable.Render`, which renders stored CBOR as JSON in windows, gets no canonical mode. Deterministic CBOR orders keys length-first, so a canonical render would buffer each map, which the windowed design exists to avoid. To render stored CBOR as JCS, read it with `cbor.pullReader` into a canonical `json.valueWriter`.
- Canonical output from the formats other than JSON.
- Unicode normalization of strings. RFC 8785 §3.2.2.2 does not ask for it.

## Evidence

- `tests/jcs_tests.zig`, run by `zig build test`:
  - The examples of RFC 8785 §3.2.2.3 (number table), §3.2.3 (key order, with `\u20ac`, `\r`, `\ud83d\ude00` keys) and Appendix B, through `canonicalize`, the typed write and `verifyCanonical`.
  - Number vectors: `tests/jcs/numbers.txt` lists `f64` bit patterns with the text that ECMAScript writes. `tests/jcs/gen_numbers.ts` generates it under `bun` with a fixed seed: the edge values (zeros, subnormals, `floatMax`, powers of ten from $10^{-7}$ to $10^{21}$, $2^{53} \pm 1$) and 10 000 random bit patterns.
  - For each vector, `canonicalNumberText` gives the expected text, and `verifyCanonical` accepts it.
  - The key order of keys with ASCII, U+E000–U+FFFF and supplementary characters, against a reference that converts each key to UTF-16 and compares code units.
  - Each refusal: `error.InexactNumber` for $2^{53} + 1$ as `u64`, as an integer token and as `f128`; `error.NonCanonicalJson` for whitespace, `\/`, uppercase hex, `1.0`, `1E2`, `-0`, keys out of order; `error.DuplicateField` for a repeated key; the JSON reader's error for a lone surrogate escape such as `"\ud800"`.
  - A build for `wasm32-freestanding` that calls `verifyCanonical`, so the no-heap host case compiles.
- `tests/fuzz_tests.zig`: every output of `canonicalize` on the parser fuzz inputs passes `verifyCanonical`, and `canonicalize` of it gives the same bytes.
- `tests/compile_fail/`: a `SortedMap` and an encode hook in a `.canonical` write, each with its message.
- `tests/mutants.py`: one mutant for each new guard: the surrogate rank, the $2^{53}$ bound, the exact-conversion check, the zero rule, the escape checks and the order check of `verifyCanonical`.
- `bench/json.zig`: two new scenarios, a canonical typed write and `verifyCanonical`, on the existing JSON inputs. `bench/JSON.md` records their first numbers next to the plain write and the plain parse.
- `README.md`: a section on JCS that states the rules of this document that a user needs, and the note on untagged unions.
