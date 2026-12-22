# Untagged unions: the variant is chosen by the kind of the value

A tagged union (`union(enum)`) is written as its variant name, or as a one-entry map of name and payload, and read from that
form only. Some data has no tag: the next value is a number, a string, a list or a map, and that alone says which variant it
is. `serde.union_repr = .untagged` drops the tag. The variant is chosen by the kind of the value in the input, and a write puts
out the payload alone.

Scope: CBOR and JSON; the whole-input typed read, the resumable (CBOR) read, the typed write and the resumable write. `Wire(T)`
and every tagged union keep their behavior. A format that has no union support (every format but CBOR and JSON:
`supports_unions` is declared by the CBOR and JSON serializers, deserializers and `chunk.Reader` only) already stops at compile
time with "format X does not support unions" for an untagged union.

## Decisions

### D1. The kind of a value is a property of its token, never of its numeric value

The kinds are `diagnostic.Kind` without `.tag`: `null`, `bool`, `integer`, `float`, `string`, `bytes`, `array`, `object`. An
integer token is an integer and a float token is a float, in JSON (a fraction or an exponent makes a float, so `-0` is an
integer and `-0.0` a float) and in CBOR (major type 0 or 1 is an integer, major type 7 with a float width is a float).

A JSON integer *field* is another matter: it takes a whole number in any spelling (`2.0`, `1e2`), decided on the digits of the
text, because JSON has one number type and the writer's spelling carries no meaning there. A union has to choose between two
variants that both take a number, so it has only the token to go by. The reasons below hold for that choice.

**Rejected: an integral value is an integer.** Both readings fail the round trip of the writer:

- Dispatch on the value (`2.0` selects the integer variant when there is one). A float variant holding `3.0` is then written as
  `3` or `f94200` and reads back as the integer variant: the union does not return what was written.
- A float variant writes an integral value as an integer, as dCBOR does. That differs from the deterministic encoding zerde
  writes (`f94000`), makes the encoding of a payload depend on whether the union also has an integer variant, and a strict read
  would have to refuse `f94000`.

**Rejected: numeric reduction as a union option** (`serde.numbers = .normalized`). Reduction of integral floats is the dCBOR
application-profile rule (draft-mcnally-deterministic-cbor-11); it is not part of RFC 8949 §4.2 or of CBOR/CDE
(draft-ietf-cbor-cde-12), and it applies to every number in an item, not to one union. A per-union switch would leave one item
partly reduced. The general form is a CBOR format option, written and checked for every float, which the token rule needs no
change for: a reduced `2.0` is an integer token, so an untagged union reads it as the integer variant.

Prior art for the token rule: pydantic v2 smart mode takes an exact type match (an `int` stays `int` in `int | float`); msgspec
allows an int and a float in one union and dispatches on the type of the input; `zerde.Value` keeps `.integer` and `.float` by
token; serde_json's `Number::is_f64` is true for `256.0` and false for `64`; serde's untagged enum reads `2.0` as the `f64` variant
and `2` as the `i64` variant when `i64` is declared first.

### D2. The number rule

A union has at most one variant of kind `integer` and one of kind `float` (two of a kind overlap: a compile error).

| variants present | integer token | float token |
| --- | --- | --- |
| integer and float | integer variant | float variant |
| integer only | integer variant | the integer variant's own read decides: JSON takes a whole number (`2.0`, `1e2`) and refuses `2.5` with `error.UnexpectedType`; CBOR refuses any float with `error.UnexpectedType` |
| float only | float variant, widened as a plain `f64` field does | float variant |

- With both variants, an integer token that the integer variant's type cannot hold (`300` for a `u8`, `-1` for a `u32`,
  `100000000000000000000` for an `i64`; a CBOR head of major type 0 or 1) goes to the float variant, which rounds it as it
  rounds any float. serde does the same. The test is the range of the type the variant is read through (`Plan.integer_type`: an
  integer itself, a packed struct's backing integer, an enum's tag type, `i128` for a tagged union with integer keys, the carrier
  of a nested untagged union), so a bounded integer (`max`) or an integer-repr enum still refuses a value of its own type that it
  does not take (`error.ValueOutOfRange`, `error.InvalidEnumTag`). The variant of a number thus depends on the type's range,
  which is why a target-sized type (`meta.isTargetSized`: `usize`, `isize`, the C integer types) as the integer variant beside a
  float variant is a compile error: the variant that `2^40` goes to would depend on the target. With one number variant there is
  no pick, so an integer that does not fit is the usual `error.IntegerOverflow`.
- A float variant reads a non-finite or out-of-range float by the existing float rules: JSON `1e999` is
  `error.FloatOutOfRange`; CBOR NaN and infinity are values unless `refuse_non_finite`; `refuse_negative_zero` refuses `f98000`.
- The one-variant rows mirror a plain field, where `f64` takes an integer token and `i64` takes a float token as its format's integer field does (JSON: a whole number; CBOR: none). A strict CBOR
  read takes integer `02` for a float-only union, as a strict `f64` field does: two encodings of one value, the existing
  float-field rule.

### D3. A float variant writes a float token

- CBOR: `emitFloat` already writes a float head (`f94000` for 2.0 when deterministic).
- JSON: the float text of an untagged float payload is `floatText` with `.0` appended when it has neither `.` nor `e`: `2` is
  `2.0`, `-0` is `-0.0`, `100000000000000000000` is `100000000000000000000.0`; `1e+21`, `1.5`, `5e-324` are unchanged. It reads
  back as a float token with the same value, `-0.0` included. The serializer method `emitFloatAsFloat` does it, with a body of
  its own (`emitFloat` is not changed). Only the float payload of an untagged union uses it: a plain `f64` field, an element of
  `[]const f64` and every existing output stay as they are. A canonical write (`json.WriteConfig.canonical`, RFC 8785) is the
  exception: JCS cannot keep `2` and `2.0` apart, so `emitFloatAsFloat` writes what `emitFloat` writes, with no `.0`, and a
  union with an integer and a float variant reads that `2` as the integer variant. serde_json, msgspec and Python mark an integral float such as `2.0`
  the same way; JavaScript and zerde's `floatText` write `2`.
- JSON, then CBOR, then JSON through typed untagged unions keeps the kind, and a second pass gives the bytes of the first.
- Paths that know no types write the float of a CBOR item as JSON in the ECMAScript form and so lose the float kind:
  `resumable.Render`, `zerde.Value`, `json.valueWriter` and the transcoder CLI. An untagged JSON reader gets the integer variant
  for a float that went through them. This limit is documented, not removed: such a path cannot tell which floats belong to an
  untagged union. Read with a typed untagged union, or use a union with a float variant and no integer variant, which takes `2`
  as well. The pull readers, and so `zerdeDecode` hooks, see a number as a token too: a JSON `2.0` is a float event whose text is
  gone, so a hook cannot apply the digits method of an integer field by itself (`reader.readTyped` runs the typed read, which
  does). **Rejected: a JSON write option that writes every float with a point**: it changes the output of every float in every
  path, which is a different feature.

### D4. The kind of each payload type

`untagged.zig` computes the kinds a variant takes from its payload type. The result depends on the format only through one fact,
whether it has a byte-string kind (`has_byte_strings`); JSON has none, so bytes fold into `string`.

Exclusivity by kind, checked when the type is compiled, is the rule of Avro ("unions may not contain more than one schema with
the same type", except named types) and of msgspec (at most one int-like, one str-like, one object-like and one array-like type,
and one untagged struct). serde's untagged enum is a different contract: first success in declaration order, which cannot run
on a chunked stream that cannot rewind, as the resumable read is (D5).

| payload | kinds |
| --- | --- |
| `void` | null |
| `bool` | bool |
| integer, packed struct, enum with `meta.effectiveEnumRepr(T, cfg) == .integer` | integer |
| float | float |
| exhaustive enum with `meta.effectiveEnumRepr(T, cfg) == .name` | string only |
| non-exhaustive enum with `meta.effectiveEnumRepr(T, cfg) == .name` | string and integer: a value without a name is written as its number |
| `[]u8`, `[]const u8` | string |
| `[N]u8`, `ByteString` | bytes (string in a format without byte strings) |
| any other slice or array | array |
| struct (not packed, not a tuple), `SortedMap` | object |
| untagged union | the union of its variants' kinds |
| tagged union | per variant: without payload, string (integer when its key is an integer); any other, object |

A compile error names the variant and gives one reason: an optional (a `void` variant is the null), a pointer to one value (not
followed, so that a recursive union goes through a slice or a `SortedMap`), a `Raw`, a type with `zerdeDecode` or `zerdeEncode`, a tuple, any other type. A recursive type is fine: `[]const Self` and
`SortedMap(Self)` are array and object whatever they hold.

`effectiveEnumRepr` lets a call-site `enum_repr` win over the type's, so a call-site `enum_repr = .integer` can turn a valid
untagged union (`union { code: Code, n: i64 }` with `Code` in name form) into an overlap compile error.

An exhaustive name-form enum takes `string` only. A plain enum field in name form also reads an integer token (strict CBOR refuses it).
Under dispatch the only cross-kind acceptance is a float variant taking an integer token, because every integer is a number a
float can hold; an enum's number is a second spelling the writer never produces for a value with a name. A non-exhaustive enum
has values without a name, and the writer produces their number, so its number is a kind here.

Overlap is two variants that take one kind after the fold: two structs, a struct and a `SortedMap`, `i32` and `i64`, `[]const u8`
and `ByteString` in JSON, an untagged union that takes null and a `void` variant. The error names the union, both variants and
the kind.

### D5. Declaration

`pub const serde = .{ .union_repr = .untagged }` on a tagged union; `.external` is the default and the tagged form. The spelling
is serde's term and follows `enum_repr`. It is a property of the type: a call-site `union_repr` is a compile error where a union
is walked. For an untagged union, `rename_all` in its `serde`, and `rename` or `key` in `serde.fields.<variant>`, are compile
errors (the variants have no names on the wire); the bounds (`min`, `max`, `min_len`, `max_len`, `elem`) apply to the payload as
for a tagged variant. An optional of an untagged union that takes null (directly or in an untagged union it holds) is a compile
error, in the write and the read: `Some(null variant)` would read back as `none`.

zerde's `.untagged` is not serde's `#[serde(untagged)]` in these ways:

- **Order.** serde tries the variants in declaration order and takes the first that parses; zerde picks the variant of the value's
  kind whatever the order. serde reads `2` into `{F(f64), I(i64)}` as `F(2.0)`, zerde as `I(2)`.
- **Overlap.** serde accepts `{A(i64), B(i32)}` and always picks `A`; zerde makes two variants that take one kind a compile error.
- **A variant that fails.** serde goes on to the next variant; zerde has picked one and reports its error (an integer token that
  fits the integer variant but is refused by its bound is `error.ValueOutOfRange`, not a try of the float variant).
- **Size.** zerde decides an integer token's variant by the range of the integer variant's type, serde by the first variant that
  parses. They agree for `{u8, f64}` given `300`: both read `300.0`.
- **JSON `-0`.** serde_json reads `-0` as the float -0.0; zerde reads it as the integer 0, because RFC 8259 writes it as a number
  without fraction or exponent and the integer field rule reads it as 0 in every integer field.

The reason for the difference of order and overlap is the resumable read: it cannot go back over chunks it has taken, so it has
to pick before it reads.

### D6. What a format supplies

`supports_unions`; `has_byte_strings` when it has a byte-string kind (CBOR, the chunk reader, and the MessagePack and BSON
deserializers, which have no unions); a deserializer's `peekIntegerFits(T)` (whether the number in front is written as an integer that fits `T`; nothing is taken), called only when a union has both number variants;
optionally a serializer's `emitFloatAsFloat`, for a format whose float text can read back as an integer token (JSON).
`typed.bytesKinds` uses the same predicate as `untagged.hasByteStrings`.

## Design

### Read

`deserializeUnion` branches to `deserializeUntagged` after its `supports_unions` check. The whole-input and the resumable read are
one function, as `deserializeOptional` is: it takes its frame with `enterRead(rc, &local)`.

```
plan   = comptime untagged.plan(T, cfg, hasByteStrings(D))
level  = enterRead(rc, &local); defer leaveRead(rc)
first  = level.phase == 0
if first:
    index = pickVariant: peekKind; a number goes by peekIntegerFits(integer_type) when both number variants exist (an integer token that fits goes to the integer variant, anything else to the float variant), else to the one
    index orelse return error.UnexpectedType            // nothing is consumed
    if the payload is void: readNull; dest = unionVoid; return
    level.pick = index; level.phase = 1
deserializeVariantPayload(..., s.unionDest(T, name, dest, first), ...bounds of the variant)
level.* = .{}
```

The dispatch only peeks, so a resumable read that runs out of chunk at the head returns `NeedMore` with `level.phase` still 0 and
peeks again. `pick` survives chunk boundaries, so a payload read in several chunks goes on into the same variant with `init =
false`. The payload is read by the same walk as a field's value, so strict CBOR checks, duplicate-key refusal, `SortedMap`
ordering, bounds, `trusted_text` and limits hold. The sink protocol (`unionDest`, `unionVoid`) makes `wire.decode`,
`wire.Resumable` and `wire.StreamResumable` read it with no change.

### Diagnostics

`expectedKinds` has an untagged arm: the plan's kinds, plus `integer` when there is a float variant. A mismatch at the union
reports the union's kinds, including a dispatched payload that refuses its token (an integer-only union given `2.5` reports
`expected integer or string, found float`). `noteFailure` keeps the first note and the innermost wrapper runs first, so
`deserializeVariantPayload` notes no kind mismatch (`UnexpectedType`, `UnexpectedToken`, `InvalidNumber`, `UnexpectedTag`); the
wrapper around the union does, with the union's kinds. Any other failure of the payload (a bound, a range) is noted by the
payload, as a field's is. A failure deeper inside the payload was noted by the wrapper there. A tagged union keeps reporting the
payload's kinds. A payload adds no path segment: the variant has no name on the wire.

### Write

`serializeValue`'s union arm branches to `serializeUntagged` after its two compile errors. It checks the plan (so a write-only use
gets the compile errors) and writes `null` for a variant without payload, `emitFloatAsFloat` for a float payload where the
serializer has it, and the payload otherwise. It enters no `Level`: the variant is a function of the value and the payload's own
levels carry what a resumable write has done.

### Depth, frames and sizes

A tagged union is a container on the wire; an untagged union is not. `untagged.unionDepth(T)` is 1 for a tagged union and 0 for an
untagged one, and every walk that counts nesting uses it: `wire.zig` `typedOwned`, `rebuildOwned`, `checkBytes`,
`assertStreamChecks`, `holdsStreamText`, and `rebuild` (whose `enter` and `leave` hold `wire.encode` to the read's `max_depth`).
In `resumable.zig`, the read takes one frame for the union (it holds `level.pick`) but the frames go on into its payload:
`wrapFrames` of an untagged union is `1 +` the most `wrapFrames` of its payloads, and `mostFrames` of it has no `wrapFrames`
term of its own. A recursive untagged `Json` at `max_depth` 128 needs 258 frames. `longestKey` skips the variant names of a
untagged union, which sizes the read state's key buffer and `Writer.min_window`. No tag is written or read and no key is
allocated, so the byte terms of the region sizes charge only the largest variant.

### Reflection

`reflect.unionRepr(T)` and `reflect.variantKinds(T, cfg)` (the kinds each variant takes in a format with byte strings).
`reflect.variants(T, cfg).wire` and the `wire` key of `wire.describe` name nothing on the wire for an untagged union.

## Counterexamples considered

- `1e2` in JSON with both number variants is the float 100.0, not the integer 100: the token has an exponent. `300` with `{u8, f64}` is the float 300.0: the integer variant cannot hold it.
- A producer that writes `2` for the float 2.0 (JavaScript) reaches the integer variant of a union that has one. A union that
  needs `2` and `2.0` to be one number has a float variant and no integer variant (D2).
- A float variant's whole value read back from CBOR (`f94000`) goes to the float variant, from JSON `2.0` too: the same token goes
  to the same variant in every format that writes it.
- `{usize, f64}` would send `2^40` to the integer variant on a 64-bit target and to the float variant on wasm32: compile error.
- A path that knows no types (`resumable.Render`, `zerde.Value`, `json.valueWriter`, the transcoder) writes the float 2.0 as `2`,
  so an untagged union that reads that JSON gets the integer variant (D3). Documented; no new option.
- Strict CBOR and a float-only union read `02`: accepted, as a plain `f64` field accepts it. A boundary that needs one encoding
  for a number adds an integer variant, which then refuses `f94000`.
- `?Scalar` where `Scalar` has a null variant is a compile error, not a silent `Some(.none)` read back as `none`.
- `[]const u8` and `ByteString` in one union work in CBOR and are a compile error in JSON, with the overlap named.
- Two structs in one union overlap (object): keep the tagged form.
- A payload that is a tagged union takes string and object; a text or struct variant beside it overlaps.
- A CBOR tag is never a kind: `error.UnexpectedTag`, as for every typed field.
- A recursive union (`array: []const Self`, `object: SortedMap(Self)`) compiles and reads; depth is bounded by `max_depth` and the
  resumable state is sized by it.

## Checks

Tests are in `tests/untagged_tests.zig` and `tests/compile_fail/untagged_*.zig` (and `stream_check_untagged_depth.zig`): a round trip
of every variant in JSON, lenient and deterministic CBOR; the number rule in both formats; what a float variant writes; the kind
surviving a transcode; text against bytes; null; diagnostics (the union's kinds, a bounds failure, a wrong field, tags); the
payload's own rules; the resumable read cut at every offset and byte by byte; the resumable write in the smallest windows; a
recursive type to `max_depth`; `Wire` regions of exactly `regionSizes` and `encodeArenaSize`; reflection; a differential test
against `zerde.Value` with an independent oracle; fuzz targets; corpus fixtures. `tests/mutants.py` has a mutant for each guard,
and the six `wire.zig` depth mutants that existed are re-pointed to the new text.

## Benchmark impact

- The untagged branches are comptime: `deserializeUnion` and `serializeValue` return into `deserializeUntagged` and
  `serializeUntagged` under `if (comptime meta.unionRepr(T) == .untagged)`, so a type without the option instantiates the same code
  as before. `peekIntegerFits`, `emitFloatAsFloat` and `has_byte_strings` are used only by an untagged union.
  `deserializeFieldValue` keeps its signature (`deserializeBoundedOrPlain` is an inline helper of the same body).
- `json.emitFloat` is not edited. This is a claim by construction; `bench-json`, `bench-cbor` and `bench-wire` (which writes and
  reads a tagged union) decide it.
- `docs/formats.md` and `src/cbor.zig` are inputs of `bench-bulk` (`build.zig`), so its rows can move for that reason alone.
- Untagged cost: one `peekKind` and a switch per union value, plus one number-token scan in JSON when the union has both an
  integer and a float variant; no allocation for the dispatch.
