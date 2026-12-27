# API: options and shapes to decide

Design notes for deferred changes to the public interface. Each item states the problem with evidence in `src/`, a
proposed design, the open questions, and the test that accepts it.

## (a) An integer as decimal text, per field

**Problem.** A JSON reader in another language may hold every number as a binary64, so an integer beyond 2^53 is not safe to send as a JSON number. Hosts that pass 64-bit identifiers or amounts through such readers send them as strings. zerde cannot read or write an integer field as a string. A canonical write (RFC 8785) refuses an integer that an `f64` does not hold exactly (`error.InexactNumber`), and Appendix D of the RFC recommends a string for one.

**Design.** The serde option `int_text = true` of a field, stated by the type or the call. In JSON the integer is written as a string of its digits, and is read from such a string or from a number, because the type leaves one meaning for either.

- **Where it goes.** On a field, or a variant with a payload of a tagged union, whose type is an integer or an optional of one. For the items of a list or an array and the values of a `SortedMap` it goes in `.elem`, as `bytes` does, at any depth. The call goes before the type. It is a compile error on any other type: a packed struct and an enum are integers with names of their own, and `zerde.Timestamp` has its own text.
- **No option of a type or of a call as a whole.** One that reached every integer below it would turn counts and versions into strings that no reader expects. A type names the fields.
- **The text.** An optional `-` and decimal digits, without a leading zero, `+`, point, exponent or white space: the integer grammar of RFC 8259 section 6. A write puts out `"0"` for zero. A read takes `"-0"` as zero, as it takes the number `-0`. The text is compared after its escapes are decoded. Any other text is `error.InvalidNumber`, and one that the type does not hold is `error.IntegerOverflow`. `min` and `max` apply to the value.
- **Null.** An optional field writes and reads `null` as before. The string `"null"` is `error.InvalidNumber`.
- **Memory.** A read allocates nothing. The longest text of a type is its digits and a sign, so a read decodes at most that many bytes on the stack, and a longer text is refused by its grammar or by its size: digits only is `error.IntegerOverflow`, and anything else `error.InvalidNumber`. `max_string_len` counts the text, as it counts any string.
- **Other formats** look at the option as little as they look at `bytes`. A type is read in more than one format, and CBOR, MessagePack, BSON, YAML, TOML, ZON and the binary format hold the integer. The namespace of a format states that it takes the choice, beside `bytes_choice` in `untagged.Form`.
- **Untagged unions.** On a variant of one it is a compile error. Its variant would take the kinds integer and string, and a text that is no integer would be refused where the reader of the union expects the variant of text.
- **Structure.** The option travels to the value in the `Reach` that carries `bytes`. `meta.bytesDepth` and `meta.fieldBytes` find how deep an option goes in `.elem` and which statement of it is first. They become functions of the option's name and of the type it applies to, so `bytes` and `int_text` have one rule. The typed walk calls `readInt` or `emitInteger` with the choice as a compile-time argument, in the formats that state it. A field without the option compiles to the code that it has now.
- **Resumable writes, canonical JSON and hooks.** The text is one token, so it is written whole in a window, and `Writer.min_window` counts its two quotes. A canonical write puts out the text of any integer. A hook writes and reads text itself.
- **Reads in the wire layout.** `wire.decode` of JSON reads the text into the same layout, and it takes no room in `output` or `scratch`.
- **Without a schema** nothing changes: a `Value` keeps the string.
- **Reflection.** `reflect.fields` gives the choice with the bounds of a field, so a generator can state the type `string`.

**Rejected.** An enum with a value for each encoding, as `bytes` has: there is one text form in use. The name of ProtoJSON's rule for each `int64`: it would depend on the width of the type, and a program could not see it in the schema. Accepting `"1.0"` and `"1e2"`, which ProtoJSON does: no encoder writes them, and a second grammar for the text would differ from that of a number.

**Acceptance.**

- Round trips at the edges: `0`, `-1`, `maxInt(u64)`, `minInt(i64)`, `maxInt(u128)`, and an integer of more than 128 bits. A number is read too.
- Refusals of `"+1"`, `"01"`, `"1.0"`, `"1e2"`, `" 1"`, `""`, `"-"` and of a text of 1,000 digits, each with a mutant, and each without an allocation.
- `"\u0031"` is 1. The option in `.elem` of a list, an array, a list of lists and a `SortedMap`, from the type and from the call.
- The same type goes through each other format, and its bytes there are those without the option.
- Canonical JSON of 2^53 + 1 with the option, and `error.InexactNumber` without it.
- A resumable write in the smallest window, and a `wire.decode` into buffers of exactly the stated size.
- Compile errors for each type and place named above.
- Real output of an encoder that sends integers as strings: Go's `,string` tag, and `protojson`.
- No instruction count of a JSON parse or write without the option rises.

## (d) `typed_resume.zig` and CBOR

**Problem.** The resumable typed walk imports `cbor` directly (`src/typed_resume.zig`). Its module doc says the reader
is strict CBOR, which is true. But the import would stop a resumable lenient-CBOR or JSON reader from reusing the walk.

**Proposed design.** Move the CBOR parts behind the deserializer protocol, as `isStrict` and `keysAscend` are, when a
second resumable reader is built.

**Open questions.** Depends on (d) of `plans/streaming.md`. Without a second resumable reader there is nothing to gain.

**Acceptance.** `typed_resume.zig` no longer imports `cbor.zig`, and the resumable read tests pass unchanged.

## (e) The size of a default JSON deserializer

**Problem.** Every `JsonDeserializer` carries the lists that only an extras field uses (`extras`, `extra_keys`,
`src/json.zig`), in every read.

**Proposed design.** One lazily created struct for the extras state, so a read without extras carries one pointer.

**Open questions.** Whether the saving shows in any benchmark. The deserializer is on the stack.

**Acceptance.** `@sizeOf` of the deserializer falls. `bench-json` rows are unchanged or better.

## (f) The cost of a `zerde.value` read

**Problem.** An untyped read grows each array and object one item at a time (`parseObjectValue`, `src/value.zig`)
and copies every key (`Bytes.fromTokenOwned`), even into an arena. Every read refuses a repeated key, so the untyped JSON
read also keeps a key record. `bench/JSON.md` records its cost.

**Proposed design.** Pre-size from `objectLen` and `beginArrayLen` where the format states a count. Let an arena-backed
parse keep borrowed keys.

**Open questions.** How `Value.deinit` frees a borrowed key when the parse was not arena-backed.

**Acceptance.** The `value parse` rows of `bench-json` improve. The value tests pass under the testing allocator.

## (g) Skipping a JSON value costs more than reading it

**Problem.** A read of the large benchmark document into `struct {}`, which skips every value through `JsonDeserializer.skipValue`, took 149.3 to 150.7 ms,
and the full typed read took 116.5 to 116.6 ms (Zen 5, ReleaseFast, 25 November 2026). The probe is not in the
repository. The cause is not known, and nobody has measured it since.

**Proposed design.** Profile the skip, then make it no slower than a typed read of the same value.

**Not chosen: a first pass that finds the strings and the structure, as simdjson does.** Nobody has built or measured one. Three measures on the same document
say what it could remove from the parse, and none is a ceiling: 5.5% for the scan of every string on its own, some 9 of 116 ms for the width of the scan, and 20%
for all string and key functions, which also copy and compare. An index of the whole document takes up to 4 bytes for each input byte, which would
add a term to the region sizes of `wire`. An index of a window of the input has a fixed size, but the resumable reader must then handle positions that
cross a window.

**Open questions.** Whether a skip can leave out a check that the typed read makes. A skipped value is checked in full today.

**Acceptance.** The skip of the large document is no slower than its typed read, and each refusal stays.
