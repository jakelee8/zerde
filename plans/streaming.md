# Streaming: resumable writes and reads that are not built yet

Design notes for deferred work. Each item states the problem with evidence in `src/`, a proposed design, the open
questions, and the measurement or test that accepts it.

## (a) A resumable gather

**Problem.** `gather.encode` (`src/gather.zig`) writes the whole skeleton of a frame into one caller region. A host
that streams large frames, with many byte strings left out of the skeleton, needs a region as large as the whole
skeleton. For thousands of entries that is hundreds of kilobytes. `resumable.Writer.fill` (`src/resumable.zig`) writes
in windows but does not support gather: `CborSerializer.emitBytesPart` and `emitRawPart` (`src/cbor.zig`)
always copy.

**Proposed design.**

- When a gather write is on (the serializer's `gather` state, `src/cbor.zig`), `emitBytesPart` and `emitRawPart`
  record a `GatherRef` for an item of at least `min_len` bytes and leave its bytes out, as `emitBytes` and `emitRaw` do.
- A full refs slice is `error.WindowFull`, so the caller drains the refs with the window.
- `resumable.Writer.fill` returns the window's refs, each with a `skeleton_offset` relative to the window.

**Open questions.** Whether the refs slice belongs to the cursor or is passed to each `fill`. How a caller learns that a
window ended because the refs, not the bytes, were full.

**Acceptance.** Compute within 1.15× of `gather.encode` on the same rows of a new `bench-wire` case. A test joins the
windows and their refs and compares the result with `serializeWith`, for every window size from `min_window` up.

## (b) The per-token cost of the resumable writer

**Problem.** A resumable write of a frame that fits in one window costs more than `serializeWith`, by a fixed amount per
`fill` and per token. Every token reserves room first (`typed.ResumeState.reserve`, `src/typed.zig`). The state holds
a level for every possible depth (`ResumeState.levels`, `src/typed.zig`), which `fill` initializes.

**Proposed design.** Measure the fixed cost of one `fill` on a frame that fits one window before choosing. Candidates:

- a speculative write of the whole item with a rollback when the window is short; this is exact for CBOR, while the JSON
  serializer stack needs a snapshot;
- `ResumeState.levels` sized from the type's depth, as the reader's `frameCount` does (`src/resumable.zig`);
- room reserved once for a subtree whose size is bounded at compile time.

**Open questions.** Which candidate the measurement favours. Whether a caller should use the whole write instead when the
frame's bound fits the window.

**Acceptance.** Within 1.15× of `serializeWith` on small frames (hundreds of bytes) in `bench-wire`, in ReleaseFast and
ReleaseSafe.

## (c) A resumable canonicalizer (open)

**Problem.** `cbor.canonicalizeInto` (`src/cbor.zig`) has no resumable form. It sorts each map before it writes the
first member (`CanonicalWriter`, `src/cbor.zig`), so a window cannot be written until the map's entries are indexed.

**Proposed design.** None yet. A bounded design would index the entries of the open maps in caller scratch and write the
sorted entries one window at a time. It needs an upper bound on the entries of one map.

**Open questions.** Whether callers accept such a bound, or the canonicalizer stays whole-buffer only.

**Acceptance.** Output equal to `canonicalizeInto` for every window size, on the inputs of the canonicalize tests.

## (d) Resumable lenient-CBOR and JSON readers (open)

**Problem.** `resumable.Decoder` and `wire.Resumable` read strict CBOR only (`src/resumable.zig`). A server that
streams a public body, which arrives as lenient CBOR or JSON, has no resumable read.

**Proposed design.** Chunked readers for lenient CBOR and JSON that implement the same deserializer protocol as
`chunk.Reader`, so the typed walk (`src/typed_resume.zig`) is reused. JSON needs a tokenizer that can stop inside a
number, a literal or an escape.

**Open questions.** How a lenient read keeps its key record (repeated keys, `src/repeat.zig`) across chunks. The record
now borrows from the input, which is gone by then.

**Acceptance.** For every cut and pair of cuts of the corpus inputs, the read gives the value or the error of the whole
read.

## (e) A wire decoder that can move between calls (open)

**Problem.** `resumable.Decoder` can move between two chunks, and `wire.Resumable` cannot: `ResumableIn.init` (`src/wire.zig`) sets it up in place,
because it stores `&self.regions` and `&self.arena`. A host that keeps many uploads in flight cannot copy its state out and back.

**Proposed design.** Two options:

1. each call makes the list of regions and the arena anew from the caller's region and an offset, so that the state holds neither pointer;
2. a snapshot and restore at the same address.

**Open questions.** Whether anything else in the state points into it. What the first option costs on every access.

**Acceptance.** A test moves the state (a `@memcpy` to another address) between every pair of chunks and gets the value
of the whole read.

## (f) `SortedMap` keys in positions mode

**Problem.** In positions mode (`wire.StreamResumable`), a `SortedMap` key is copied so that the next key can be compared
with it. The bound charges each key `max_string_len` (`src/wire.zig`, `typedOwned`, the `zerde_sorted_entry` case). A
frame with many maps then needs a much larger region.

**Proposed design.** Compare the next key with the previous one in the stream, by its position, without a copy.

**Open questions.** The previous key may be in a chunk that is already gone. The comparison needs the reader to keep the
key or a prefix-and-hash summary of it.

**Acceptance.** `streamRegionSizes` drops the per-key charge. The sorted-map resumable tests pass at every cut.

## (g) A differential property test of the canonical paths

**Problem.** Three paths produce canonical CBOR: `canonicalItem` (`src/cbor.zig`), `CanonicalWriter` and
the value writer's sort on close. Several checks refuse non-canonical input: the strict read, `verifyStrict` and the
deterministic write's check of a `Raw`. Each has its own tests, but no test checks that they agree.

**Proposed design.** A property test over generated items. Every canonical path gives the same bytes, and every strict
check refuses the same inputs.

**Open questions.** The generator. It can be shared with the fuzz layer of `plans/structure.md` (c).

**Acceptance.** The property test runs under `zig build test` and finds no disagreement. It catches a mutant that changes
one path's order.
