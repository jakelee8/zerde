# API: options and shapes to decide

Design notes for deferred changes to the public interface. Each item states the problem with evidence in `src/`, a
proposed design, the open questions, and the test that accepts it.

## (a) An integer as decimal text, per field

**Problem.** A JSON reader in another language may hold every number as a binary64, so an integer beyond 2^53 is not safe to send as a JSON number. Hosts that pass 64-bit identifiers or amounts through such readers send them as strings. An integer field of zerde reads a number token only (`readInt` in `src/json.zig`) and writes one (`emitInteger`). A canonical write refuses an integer whose exact value the text of an `f64` does not carry, such as 2^53 + 1 and 2^60 (`error.InexactNumber`). RFC 8785 Appendix D requires a string for such a number.

**Design.** The serde option `int_text = true` of a field, stated by the type or the call. In JSON the integer is written as a string of its digits. It is read from a string that holds a number, or from a number, because the type leaves one meaning for either.

- **Where it goes.** On a field, or on a variant with a payload, whose type is written as one integer: an integer, a packed struct, and an enum that the call reads and writes in integer form (`meta.effectiveEnumRepr`, so the call's `enum_repr` counts before the type's). An enum in name form is a compile error, also when a call's `enum_repr = .name` makes it one, because the option would be dropped in silence. It goes through an optional and a pointer to one value. For the items of a list or an array and the values of a `SortedMap` it goes in `.elem`, at any depth. These are the places of `bytes`, and the call goes before the type, as there. On any other type it is a compile error: a float, a text, and a `[N]u8` with or without `.elem`, whose items `bytes = .list` writes.
- **No option of a type or of a call as a whole.** One that reached every integer below it would turn counts and versions into strings that no reader expects. A type names the fields.
- **The text of a read is a JSON number,** by the grammar of RFC 8259 section 6, and gives what the same number without quotes gives in the field, a value or an error. So `"2.0"`, `"1e2"` and `"-0"` are read, as ProtoJSON reads them, and so is `"1e+21"`, which JavaScript's `String` writes for 10^21. There is one grammar and one conversion (`intFromNumberText`).
  - The grammar decides first: any other text, white space, `+` and a leading zero included, is `error.InvalidNumber`. Then the field decides, as for the number: a fraction is `error.UnexpectedType`, a value that an integer type does not hold is `error.IntegerOverflow`, a number that names no tag is `error.InvalidEnumTag`, and bits that a packed struct does not define are `error.InvalidValue`. `min` and `max` apply to the value.
  - A text is at most 64 bytes longer than the decimal digits of the largest magnitude of the type, a sign counted in the 64. A longer one is `error.InvalidNumber`. The length is counted after the escapes are decoded, so a read decodes into a buffer on the stack and allocates nothing. `max_string_len` counts the text, as it counts any string.
- **The text of a write** is the digits, with a `-` for a negative value and `"0"` for zero.
- **Another token** gives the error that it gives without the option, and an optional field reads and writes `null` as any optional field does.
- **Diagnostics.** The field expects the kinds integer and string. A refused text is reported at the start of its value.
- **Other formats** look at the option as little as they look at `bytes`. A type is read in more than one format, and CBOR, MessagePack, BSON, YAML, TOML, ZON and the binary format hold the integer. `untagged.Form` states which format takes the choice, beside `bytes_choice`.
- **Untagged unions.** In JSON a variant with the option has the kinds integer and string. The rule that two variants share no kind then refuses a variant of text beside it.
- **Without a schema** nothing changes: a `Value` keeps the string, and a hook reads and writes text itself.
- **Reflection.** `reflect.fields` and `reflect.variants` get the member `int_text: bool`. A type holds integers at one depth of `.elem` only, so one flag for the field says all.

**Structure.**

- A write and the functions of the diagnostics take the `Reach` that a read takes, in place of the lone choice of `bytes`. `Reach` gets `int_text: bool`. So one mechanism carries every option that goes down to the next struct or union. A write leaves `deny_null_lists` at its default, so that a type is compiled one time for both policies.
- `meta.bytesDepth`, `memberBytes`, `fieldBytes`, `bytesOption` and `checkBytesOption` become functions of the option, with its types as an argument. So both options have one rule for depth and precedence. `field_options` and `elem_options` get the name.
- The typed walk calls the function for a text integer where the reach states it, at compile time. A field without the option compiles to the code that it has without this change.

**The room of a token in a window.** A resumable write reserves 64 bytes for a number (`atomic_room`). The digits of a `u256` are 78, so such an integer fails near the end of a window with `error.WriteFailed`. The reserve of an integer comes from its type: its digits, a sign and two quotes, and 64 at least. `Writer.min_window` holds the largest token of the schema. This is a defect without the option too, so it is the first commit, with a test that fails before it.

**Rejected.**

- An enum with a value for each encoding, as `bytes` has. One text form is in use.
- ProtoJSON's rule for each `int64`. The form would depend on the width of the type, and a program could not see it in the schema.
- A stricter grammar for the text than for a number. It would be a second rule, and would refuse a text with one meaning.

**Documents.** `docs/schema.md` gets a section beside "Byte fields", and changes in "Options", in the kinds under "Untagged unions" and in "Reflection". `docs/formats.md` names the option where it says how a JSON integer field reads and which integers a canonical write refuses. `docs/streaming.md` states the smallest window. `docs/design.md` gets the decision and the rejected alternatives. `CHANGELOG.md` gets an entry under "Added" and one for the window under "Fixed". This item goes.

**Open questions.** None.

**Acceptance.**

- Round trips at the edges: `0`, `-1`, `maxInt(u64)`, `minInt(i64)`, `maxInt(u128)`, `maxInt(u256)`, a packed struct and an enum in integer form. A number is read too.
- Read: `"2.0"`, `"1e2"`, `"1e+21"`, `"-0"`, `"\u0031"`.
- `error.InvalidNumber`: `"+1"`, `"01"`, `"-01"`, `"1_0"`, `" 1"`, `"1 "`, `""`, `"-"`, `"null"`, 1,000 zeros, and a text one byte above the bound, with an escape and without one. `error.UnexpectedType`: `"1.5"`. `error.IntegerOverflow`: `"256"` and `"-1"` for a `u8`. `error.InvalidEnumTag`: `"256"` for an `enum(u8)`. `error.InvalidValue`: a set bit that a packed struct does not define. Each guard has a mutant, and none of these reads allocates.
- `true`, `[` and `null` give the error of a field without the option. The diagnostics of `"+1"` name both kinds and the offset of the value.
- The option in `.elem` of a list, an array, a list of lists and a `SortedMap`, from the type and from the call, and in a list variant of an untagged union.
- An untagged union with the option takes a number and a string into the variant. Beside a variant of text it does not compile.
- The same type goes through each other format, and its bytes there are those without the option.
- Canonical JSON of 2^53 + 1 with the option, and `error.InexactNumber` without it.
- A resumable write of a `u256` at every window size from `min_window` up, with the option and without it. A `wire.decode` into buffers of exactly the stated size.
- A compile error for each type and place that the first point refuses, an enum that the call puts in name form included. An enum that only the call puts in integer form is read and written as text.
- Real output of encoders that send integers as strings: Go's `,string` tag and `protojson`.
- The instruction counts of a JSON parse and write without the option do not rise. The commit states the command.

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
