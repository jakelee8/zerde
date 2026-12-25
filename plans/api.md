# API: options and shapes to decide

Design notes for deferred changes to the public interface. Each item states the problem with evidence in `src/`, a
proposed design, the open questions, and the test that accepts it.

## (a) An integer as decimal text, per field

**Problem.** A JSON reader in another language may hold every number as a binary64, so an integer beyond 2^53 is not safe
to send as a JSON number. Hosts that pass 64-bit identifiers or amounts through such readers send them as strings. zerde
cannot read or write an integer field as a string.

**Proposed design.** A per-field option, `serde.fields.<f> = .{ .int_text = true }`. The field is written as a JSON string
of JSON-integer digits (an optional `-`, no `+`, no leading zero). It is read from such a string or from a number, as ProtoJSON
reads an `int64`, because the type leaves only one meaning for either. A reader accepts text only on fields that ask for it. The
option is not global, because a global flag would change every integer of a frame.

CBOR and the other formats with exact integers ignore the option: it sits on the type, and one type is read in more than one
format. `zerde.value` needs nothing for it: a `Value` has no schema, so the string stays a string.

**JCS.** A canonical write (RFC 8785, `json.WriteConfig.canonical`) refuses an integer that an `f64` does not hold exactly,
or whose canonical text names another integer, with `error.InexactNumber`. This option is how such an integer is carried in
canonical JSON: as a string, as RFC 8785 Appendix D recommends.

**Open questions.** None.

**Acceptance.** Round-trip tests at the edges (`0`, `-1`, `maxInt(u64)`, `minInt(i64)`). A number is read too. Refusals of `"+1"`,
`"01"`, `"1.0"` and `"1e2"`. A mutant for each refusal.

## (b) `json.WriteConfig.sort_keys`

**Problem.** `sort_keys` defaults to `true` with CBOR's length-first order (`src/json.zig`): shorter keys first,
then bytewise. That is neither insertion order nor the order of RFC 8785 (UTF-16 code units). `value.serialize` writes a
map in its stored order. A caller who reads "sort keys" expects a lexicographic order.

**Proposed design.** The default keeps the order in which the keys are written, as `value.serialize` does. The option gets a name
that says its order, for example `cbor_key_order`. `resumable.Render` writes what `valueWriter` writes, byte for byte. That holds
under the new default, because stored deterministic input is already in length-first order.

**What depends on it.** `tests/events_tests.zig` expects sorted keys from a writer without options. `tests/jcs_tests.zig`,
`tests/values_tests.zig` and three patterns of `tests/mutants.py` name the option. `docs/streaming.md` states the sorted default and
names `.sort_keys = false`.

The RFC 8785 order is not a third choice of this option: a
`valueWriter` with `canonical` sorts by UTF-16 order whatever `sort_keys` says.

**Acceptance.** The render-equivalence tests pass under the new default. The change is a `### Breaking` entry.

## (c) Fewer, clearer wire entry points

**Problem.**

- Six size functions in three pairs: `regionSizes` / `maxArenaSize`, `resumableRegionSizes` / `maxResumableArenaSize`,
  `streamRegionSizes` / `maxStreamArenaSize` (`src/wire.zig`).
- `resumable.Reading` takes a public `positions: bool` (`src/resumable.zig`).
- `gather.Ref` is `cbor.GatherRef` under a second name (`src/gather.zig`).
- `chunk.Reader` and `chunk.RawScan` (`src/chunk.zig`) are public through `zerde.chunk` (`src/root.zig`),
  though only the resumable read uses them.

**Proposed design.** One `Sizes` per read mode, with a mode argument and a `total()`. Named types for the two `Reading`
layouts in place of the flag. One home for the gather reference. `chunk` is not public: no example, benchmark, test or tool uses it. `docs/streaming.md`
presents `zerde.chunk.Reader` to users, and that text goes.
The old names go in the same change, as the project's convention is a clean cutover.

**Open questions.** None.

**Acceptance.** Every caller in `src/`, `tests/`, `bench/`, `examples/` and `bin/` uses the new names. The wire
section names only the new entry points.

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
