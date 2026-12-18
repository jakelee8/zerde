# JSON Canonicalization Scheme (RFC 8785)

zerde writes, makes and checks JCS text: the one JSON form of a value that RFC 8785 defines, so that a hash or a signature over it is stable. Three entry points cover the uses:

- A typed or `zerde.Value` write in canonical form, from Zig data.
- `json.canonicalize`: JSON text in, its canonical form out. It allocates.
- `json.verifyCanonical` and `json.isCanonical`: a check that text is already canonical. It takes no allocator and keeps a fixed stack of 128 levels, so a host with no heap can run it. An example is a Durable Object that only verifies what a Worker canonicalized.

Every number keeps its exact value. No path rounds a number. A value that the canonical form cannot carry exactly is refused with `error.InexactNumber`.

Scope: JSON. Every other format keeps its behavior. Carrying a large integer as a JSON string, as RFC 8785 Appendix D recommends, is the separate design `plans/api.md` (a), and is not part of this work.

## Rules of the canonical form

| RFC 8785 rule | What zerde does |
|---|---|
| No whitespace (§3.2.1) | Every JSON writer already writes none. |
| Strings (§3.2.2.2) | The existing escaper already writes exactly JCS: `\"`, `\\`, `\b \f \n \r \t`, other bytes below 0x20 as lowercase `\u00xx`, all else as raw UTF-8. Invalid UTF-8 is `error.InvalidUtf8`. |
| Numbers (§3.2.2.3) | The ECMAScript `Number::toString` text of the IEEE `f64`, and only for a value that the text carries exactly. See [Numbers](#numbers). |
| Key order (§3.2.3) | Keys sort by their UTF-16 code units, at every level. See [Key order](#key-order). |
| Unique keys (I-JSON) | A repeated key is `error.DuplicateField`. |

## Numbers

### The exactness rule

RFC 8785 models every number as an `f64` and writes the ECMAScript text of that `f64`. A step that maps a value to an `f64` can round it. A rounded value is a different value, so zerde refuses it with `error.InexactNumber`. Every number path follows one rule:

> A number is written in canonical form only when its canonical text, read back, gives exactly the value that was given.

What "exactly the value" means depends on what the value is:

- **A float value** (`f16`, `f32`, `f64`) is a binary value. It widens to `f64` with no change. Its canonical text is the shortest text that reads back to that `f64`. So every finite float of these types is written. An `f32` `0.1` is written `0.10000000149011612`. Read into an `f32`, that text gives back the original `f32`: the text is within half an `f64` unit of that `f32`, and the nearest `f32` midpoint is about $2^{29}$ times farther away.
- **An `f80` or `f128`** is written only when `f64` holds it exactly and its canonical text, parsed back as its own type, gives the same value. The reader parses the text into the field's own type, not through `f64` (`parseFiniteFloat(f128, "0.1")` is not the `f128` that holds `f64` 0.1), so an `f128` that holds `f64` 0.1 is `error.InexactNumber`, one that holds $2^{60}$ is too, because its text `1152921504606847000` is another value in that type, and one that holds 0.5 or $2^{50}$ is written and read back unchanged.
- **A `comptime_float`** is written when `f64` holds it exactly, by the rule for a float value, because the reader reads it through `f64`. Otherwise it is `error.InexactNumber`.
- **An integer value** (any integer type, `comptime_int`, `Value.integer`) is a decimal integer. It is written only when both hold:
  1. `f64` holds it exactly, so that an `f64` reader gets the integer (RFC 8785 §3.1: number data MUST be expressible as a double);
  2. the decimal value of its canonical text equals the integer, so that an integer reader gets it. zerde reads JSON number text into an integer exactly (`number_text.integerFromDecimal`).
  - An integer with $|v| \le 2^{53}$ always passes. Its text is its decimal digits, so the write is one compare and the existing integer print.
  - Above $2^{53}$, the integer converts to `f64` and back. If that changes it, the write fails. Else its canonical text is compared with the integer by decimal value. $2^{54}$ (`18014398509481984`) and $10^{21}$ (`1e+21`) pass.
  - $2^{60}$ as a `u64` (1152921504606846976) fails condition 2: its text `1152921504606847000` names another integer.
  - 1152921504606847000 as a `u64`, and $10^{30}$ as an `i128`, fail condition 1: `f64` does not hold them, although their nearest `f64` prints as `1152921504606847000` and `1e+30`.
- **A number token in input text** (`json.canonicalize`) has no type. Its value is the exact decimal value of its text. It is canonicalized only when its canonical text has the same decimal value. The token rule has no `f64` condition: the text already names its value exactly, and `canonicalize` must accept every canonical text, `295147905179352830000` of RFC 8785 Appendix B included. `1.0`, `1e2`, `0.1` and `295147905179352830000` pass. `9007199254740993`, `1152921504606846976` and `333333333.33333329` fail. A token works from its text, so an integer token of any length is handled, also one beyond `i128`.
- NaN and infinity stay `error.NonFiniteFloat`. A token whose `f64` is infinite (`1e400`) is `error.InexactNumber`.

**Zero.** RFC 8785 writes `-0` as `0`. Negative and positive zero are equal numbers, so the rule above holds. Read back into a float, the text gives `+0`. A canonical write therefore does not keep the sign of a float zero. This is the one place where RFC 8785 decides the form against the plain write, which keeps `-0` so that it reads back as itself.

**Difference from RFC 8785.** The RFC rounds input to the nearest `f64`. Its §3.2.3 sample reads `333333333.33333329` and writes `333333333.3333333`. `canonicalize` refuses that input. Every text that zerde writes or accepts is valid JCS. zerde only refuses some input that the RFC would round. RFC 8785 §3.1 asks that data be adapted to I-JSON before canonicalization, and I-JSON (RFC 7493 §2.2) says that a message should not hold a number with more precision than an `f64`. Appendix D asks for a JSON string for such a number.

**Untagged unions.** The float payload of an untagged union is written as any float is, with no `.0` (`emitFloatAsFloat` writes what `emitFloat` writes). JCS cannot keep `2` and `2.0` apart, so a union with an integer and a float variant reads a canonical `2` back as the integer variant. Reading `2` into a float gives `2.0`, the same value.

### Where the rule lives

- `json.canonicalNumberText(buffer, value: f64) []const u8` returns `floatText` of the value, with a zero written `0`. Every canonical path calls it.
- `number_text.sameDecimalValue(a: []const u8, b: []const u8) bool` compares two JSON number texts by exact decimal value. It strips the sign of a zero, leading and trailing zeros and the point, and compares the digit strings and the decimal exponents. It allocates nothing and reads each text once. The exponent saturates as in `integerFromDecimal`, so a long exponent costs nothing.
- An integer write above $2^{53}$ checks the `f64` round trip, then prints the integer's digits into a stack buffer and calls `sameDecimalValue` with its canonical text.

## Key order

RFC 8785 sorts keys by UTF-16 code units. UTF-8 byte order is code point order. UTF-16 order differs from it in one case: a code point from U+10000 up (UTF-8 lead byte `0xF0`–`0xF4`, a surrogate pair in UTF-16) sorts before one in U+E000–U+FFFF (lead byte `0xEE` or `0xEF`).

One comparator, `meta.utf16Order(a, b) std.math.Order`, compares two UTF-8 keys byte by byte. At the first byte that differs, it ranks a byte `0xF0`–`0xF4` between `0xED` and `0xEE`. It lives in `src/meta.zig`, which `typed.zig` and `json.zig` both import. The rule is exact:

- The two keys have the same bytes before that position, so their characters start at the same places up to it.
- If both bytes are continuation bytes, both characters have the same lead byte. With a lead byte from `0xC2` to `0xEF`, both are in one block of 4096 code points or fewer. Valid UTF-8 encodes no surrogate code point, so both are single UTF-16 code units, and code point order and UTF-16 order agree. With a lead byte from `0xF0` to `0xF4`, both are supplementary characters, and surrogate pairs keep code point order among those.
- If both bytes are lead bytes, the rank above gives the UTF-16 order of the two characters.
- A key that is a prefix of the other sorts first.

On ASCII keys the comparator costs a byte compare. Its callers:

- `meta.FieldOrder.utf16`, a new field order, sorts a struct's wire names at comptime in `typed.structFieldOrder`. A canonical write requires it: `json.fieldOrderPolicy` returns `.{ .default = .utf16, .required = true }`, as CBOR's deterministic write requires `.encoded_key`.
- A canonical `ValueWriter` sorts each map with it.
- The extras merge and the key checks below compare an escaped key from JSON text with it. A canonical key escapes only bytes below 0x20, `"` and `\`, and each escape decodes to one byte. A decoding iterator feeds those bytes to the comparator.

## API

### Write configuration and modes

`json.WriteConfig` gets `canonical: bool = false`. When it is true:

- the key order is `.utf16`, and a type that asks for another order is a compile error (the existing `effectiveFieldOrder` check);
- numbers follow [Numbers](#numbers);
- `bytes` and `trusted_text` keep their meaning.

`JsonSerializer` takes the mode as a comptime parameter, `JsonSerializer(Config, mode)`, with `mode` one of `.plain`, `.canonical` and `.canonical_buffered`. `CborSerializer(Config, deterministic)` is the precedent. A plain typed write therefore gets no new runtime branch, except in an encode hook: `json.Encoder` gets a runtime `canonical` flag (see below). The two canonical modes differ in the memory that they may use:

| | `.canonical` | `.canonical_buffered` |
|---|---|---|
| Made by | `json.serializer(writer, cfg)` with `cfg.canonical`, so also `serializeWith` and `resumable.Writer` | `json.serializeCanonical` |
| Allocator | none | the caller's |
| Struct, array, scalar, union | streams | streams |
| `SortedMap` | compile error that names `json.serializeCanonical` | sorts an index of its entries by `utf16Order`, then writes them in that order |
| `json.Raw` | must already be canonical: `verifyCanonical`, else `error.NonCanonicalJson` | canonicalized into scratch memory, then written |
| Extras field | must already be canonical, as a `Raw`; then merged (see below) | canonicalized into scratch memory, then merged |
| Encode hook (`zerdeEncode`) | a canonical `Encoder` that streams and checks key order | a canonical `ValueWriter` that sorts |

A `SortedMap` is stored in length-first order, so its canonical write needs memory for the permutation.

**Extras merge.** A canonical struct write merges its extras among the declared members in `utf16Order`, as CBOR's deterministic write merges them in `.encoded_key` order. `JsonSerializer` gets `emitExtrasBeforeName(cursor, comptime name)`. It writes each extras member whose key sorts before `name`, and returns at the first that sorts after. An equal key is `error.DuplicateField`. In `typed.zig` the `merge_extras` condition becomes "order is `.encoded_key` or `.utf16`". With `.utf16` the walk passes the field's wire name, and with `.encoded_key` it passes the encoded key as now. `finishExtras` writes the members left. A canonical extras object has its keys in order, so the merge is one pass.

**Encoder in `.canonical` mode.** `json.Encoder` gets a runtime `canonical: bool` field, as `cbor.Encoder` has `deterministic`. When it is set:

- each map key must sort after the key before it in `utf16Order`, else `error.NonCanonicalJson`, and an equal key is `error.DuplicateField`;
- the encoder keeps the previous key of each open map in a fixed buffer of `key_capacity` (1024) bytes, as `cbor.Encoder` does, and a longer key is `error.KeyTooLong`;
- numbers follow [Numbers](#numbers), and `writeRaw` takes only canonical text (`error.NonCanonicalJson`).

A hook that writes no map, or that writes its keys in order, works with no allocator. A hook in `.canonical_buffered` mode gets an encoder with the same method set and length checks that writes through a canonical `ValueWriter`, so its keys may come in any order.

**`ValueWriter`.** `json.ValueWriter` stays one type with a runtime `canonical: bool`, set from `cfg.canonical` by `json.valueWriter(allocator, writer, cfg)`. It already decides `sort_keys` at run time and buffers every map. The flag adds one predictable branch to `writeInt`, `writeFloat`, `writeRaw` and `endMap`, which is small next to the buffer copy of each map. A comptime parameter would change the public type for no measurable gain. When the flag is set, `endMap` sorts by `utf16Order` and ignores `sort_keys`, numbers follow [Numbers](#numbers), and `writeRaw` canonicalizes its text.

**`resumable.Render`.** `Render(json_cfg)` with `canonical` in `json_cfg` is a compile error. Its message names the route that works: read with `cbor.pullReader` into a canonical `json.valueWriter`. Deterministic CBOR stores keys in length-first order, so a canonical render would buffer each map, which the windowed design exists to avoid.

### Functions

All of these are in `src/json.zig` and exported through `zerde.json`, except `serializeJsonCanonical` in `src/value.zig`.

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

/// `zerde.value`: writes a Value in canonical JSON through a canonical ValueWriter.
pub fn serializeJsonCanonical(allocator: Allocator, writer: *std.Io.Writer, value: Value) !void;
```

`format_cfg` of `serializeCanonical` may set `bytes` and `trusted_text`. It sets `canonical` itself.

`canonicalize` walks a `JsonDeserializer` over the input (`sliceDeserializer` with the read limits), so a repeated key, invalid UTF-8 and a lone surrogate escape get the reader's errors. It writes each value to a canonical `ValueWriter`. It reads a value by its kind (`peekKind`): strings with `readString`, keys with `nextObjectField`, containers with `beginArray`/`nextArrayItem` and `beginObject`. A number is read with `readRaw`, which returns the token text and scans it once without converting it. The pull reader's events do not serve here, because `readNumber` converts the token to `i128` or `f64` first, and fails beyond `i128`. The token text then goes through the token rule of [Numbers](#numbers), with `std.fmt.parseFloat` for its `f64`. A text whose `f64` is infinite, such as `1e400`, is `error.InexactNumber`. The canonical text goes to a new `ValueWriter.writeCanonicalNumber(text)`, which writes a number text that the caller has checked, with no second parse.

The transcoder `bin/zerde-transcode.zig` gets a `--canonical` flag for JSON output. It writes the parsed `Value` with `serializeJsonCanonical`. The flag with any other output format is a usage error. The transcoder goes through `Value`, so the typed integer rule applies to every integer token, where `canonicalize` applies the token rule. The JSON reader also holds an integer token as an `i128`. So the transcoder refuses some text that `canonicalize` accepts: an integer token beyond `i128` (`error.InvalidNumber`), and one that `f64` does not hold exactly, such as `1152921504606847000` or `1000000000000000000000000000000` (`error.InexactNumber`; `canonicalize` writes the latter as `1e+30`). The flag's help text says so and names `canonicalize`.

### Errors

- `error.NonCanonicalJson`: `verifyCanonical` found well-formed JSON that is not canonical, or a `.canonical` write got a `Raw`, an extras item or an encoder key that is not canonical.
- `error.InexactNumber`: a number whose canonical text does not carry its exact value ([Numbers](#numbers)).
- `error.KeyTooLong`: a map key of more than `key_capacity` bytes from an encode hook in `.canonical` mode.
- A malformed text gets the errors that the JSON reader gives (`error.UnexpectedToken`, `error.InvalidNumber`, `error.InvalidUtf8`, `error.JsonNestingTooDeep` and the rest).
- A repeated key is `error.DuplicateField` in every path. In `verifyCanonical` a repeated key also breaks the strict order, and it returns `error.DuplicateField` for it.

## `verifyCanonical`

`verifyCanonical` is one pass over the input. Its state is a fixed array of 128 levels. Each level holds the container kind, whether a member came before, and for an object the span of the previous key in the input. It reads each byte once, except that it reads a key a second time to compare it with the next key.

It accepts the text only when it is exactly what the canonical writer writes:

- one value, with no whitespace anywhere, before it or after it;
- strings in valid UTF-8, with only the escapes that the escaper writes (`\/`, an uppercase hex digit, `\u0041` and `\u000a` are refused, because the writer writes `/`, lowercase hex, `A` and `\n`);
- numbers: the token is first scanned by the JSON number grammar (`Parser.parseNumberSlice`), so that `1_0`, `0x10` and `inf` get the reader's `error.InvalidNumber`. Then its text must equal `canonicalNumberText` of the `f64` that `std.fmt.parseFloat` reads from it, which must be finite. The parse uses no heap. An integer token with no leading zero, no `-0` and at most 15 digits is canonical with no parse, because $10^{15} < 2^{53}$;
- object keys in strictly rising `utf16Order`.

Text equality implies the exactness rule: a text that equals the canonical text of its own `f64` passes `sameDecimalValue` with itself. So `verifyCanonical` accepts exactly the outputs of `canonicalize`, and `canonicalize` of a verified text returns the same bytes.

The string scan uses `bulk.findStringSpecial` and `bulk.validUtf8`, which the reader already uses.

## Rejected alternatives

- **Round to the nearest `f64`, as the RFC's reference code does.** It changes values: `9007199254740993` becomes `9007199254740992`, and a `u64` 1152921504606846976 reads back as 1152921504606847000. The exactness rule refuses these.
- **Write integers as their exact digits.** The output would differ from every other JCS implementation for integers above $2^{53}$, so a signature made elsewhere would not verify.
- **Sort a `SortedMap` without memory.** A merge of its length groups needs a cursor for each distinct key length, which has no fixed bound. A selection pass costs $O(n^2)$.
- **Refuse a non-canonical `Raw` or extras item in every canonical write.** That is the CBOR precedent. A Worker that reads client JSON into a struct with extras and writes it canonical would then fail on most requests. The buffered mode has an allocator, so it canonicalizes. The streaming mode cannot, so it verifies.
- **Make every encode hook a compile error in `.canonical` mode.** That would also refuse a hook that writes one integer. The CBOR precedent of a streaming order check costs a 1024-byte buffer and no allocator.
- **Reuse the JSON deserializer for `verifyCanonical`.** It needs an allocator for its repeated-key record. The order check makes that record unnecessary, because a strictly rising order has no repeat.
- **A comptime canonical parameter on `ValueWriter`.** It would change the public type, and the writer already pays a buffer copy per map.

## Documents to change

- `README.md`: a JCS section with the rules a user needs and the untagged-union note. It points to `plans/api.md` (a) for integers that JCS cannot carry. The extras paragraph ("In JSON the object keeps the input order, and its members follow the declared ones") gets the canonical merge. The reader-modes paragraph ("JSON has one form, so it has no mode") names `verifyCanonical`.
- `plans/api.md`: item (b) loses its open question on the RFC 8785 order, because a canonical `valueWriter` ignores `sort_keys`. Item (a) states that JCS output refuses such integers, and that (a) is how to carry them.
- `plans/untagged-unions.md` D3: a canonical write is the exception to the `.0` rule.
- `CHANGELOG.md` `## Unreleased`: a feature entry for JCS. Under `### Breaking`: `JsonSerializer` takes a second comptime parameter, `mode` (the `CborSerializer` line is the precedent), and `meta.FieldOrder` gains `.utf16`, which breaks an exhaustive `switch`.
- When the work is done, this design moves into `README.md` and the docstrings, and this file is deleted.

## Evidence

- `tests/jcs_tests.zig`, run by `zig build test`:
  - The examples of RFC 8785 §3.2.2.3 (number table), §3.2.3 (key order, with `\u20ac`, `\r`, `\ud83d\ude00` keys) and Appendix B. They go through `canonicalNumberText`, `canonicalize`, the typed write and `verifyCanonical`. The §3.2.3 sample is `error.InexactNumber` as given, and passes with `333333333.3333333` in place of `333333333.33333329`.
  - Number vectors: `tests/jcs/numbers.txt` lists `f64` bit patterns with the text that ECMAScript writes. `tests/jcs/gen_numbers.ts` generates it under `bun` with a fixed seed. It holds the edge values (zeros, subnormals, `floatMax`, powers of ten from $10^{-7}$ to $10^{21}$, $2^{53} \pm 1$) and 10 000 random bit patterns. For each vector, `canonicalNumberText` gives the expected text, and `verifyCanonical` accepts it.
  - The integer rule at its edges, for `u64`, `i64`, `i128` and `comptime_int`: $\pm 2^{53}$ and $2^{53} + 1$, $2^{54}$, $2^{60}$, $10^{21}$, `maxInt(u64)`, 1152921504606847000 as `u64` and $10^{30}$ as `i128` (both `error.InexactNumber`). Each written value reads back into its type unchanged.
  - Every `f32` and `f16` class (zero, subnormal, max, a random sample) written canonical reads back into its type unchanged.
  - The token rule: `1.0`, `1e2`, `-0` and `295147905179352830000` pass; `9007199254740993`, `1152921504606846976`, `1e400` and an integer token of 50 digits that is not exact fail.
  - The key order of keys with ASCII, U+E000–U+FFFF and supplementary characters, against a reference that converts each key to UTF-16 and compares code units.
  - Extras: a member that sorts before, between and after the declared fields, in both canonical modes, and one that repeats a field.
  - An encode hook in `.canonical` mode: one integer, keys in order, keys out of order, a repeated key.
  - Each refusal of `verifyCanonical`: whitespace, `\/`, uppercase hex, `1.0`, `1E2`, `-0`, keys out of order, a repeated key, `1_0`.
  - A build for `wasm32-freestanding` that calls `verifyCanonical`, so the no-heap host case compiles.
- `tests/fuzz_tests.zig`: every output of `canonicalize` on the parser fuzz inputs passes `verifyCanonical`, and `canonicalize` of it gives the same bytes.
- `tests/compile_fail/`: a `SortedMap` in a `.canonical` write, and `resumable.Render` with `canonical`, each with its message.
- `tests/mutants.py`: one mutant for each new guard: the surrogate rank, the $2^{53}$ fast path, `sameDecimalValue`, the zero rule, the escape checks, the order check of `verifyCanonical` and of the encoder, the `f64` round-trip check of the integer rule, and the extras merge.
- `bench/json.zig`: two new scenarios on the existing JSON inputs, a canonical typed write and `verifyCanonical`. `bench/JSON.md` records their first numbers next to the plain write and the plain parse.
