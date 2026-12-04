# Handoff

## State

- `feat/deterministic-cbor` is at `fec3659` plus this file.
  - `fec3659` fixes both CBOR findings and is reviewed (approved) with signoff `ok: ready`. `cbor.serialize` stays the default write (indefinite-length maps, declaration order), as the user decided; its doc comment and the README say it is not the deterministic encoding, and a test pins both encodings. A string literal (`*const [N:0]u8`) is CBOR text again, as on `main`, through the CBOR-only trait `writes_literals_as_text`; `[N]u8`, a pointer to one and a by-value `[N:0]u8` stay byte strings.
  - Known gap, accepted by the user: MessagePack, BSON and the binary format still write a literal as bytes, as on `main`, so it does not read back into a `[]const u8` field under the strict bytes/text reads.
  - Full `python3 tests/mutants.py` (about 4 hours): mutants 88 (`cbor.zig` max_string_len), 106 (`json.zig` skipWhitespace) and 274 (`cbor.zig` trusted_text UTF-8) survive, on `0d0c7df` as well. They are guards without a killing test.
- JSON parse cost of the diagnostics work: none found. Three rounds pinned to core 3 (`taskset -c 3 zig build bench-json -Doptimize=ReleaseFast`, order rotated) of `2d9901b`, the branch tip and the tip with `peekValueKind` marked `inline`. Raw times moved by up to 30% with the `std.json` control, so ratios are taken against the control in the same run. Tip over base, medians: `parse zerde` 0.93 small, 1.00 medium, 0.95 large. `inline` was 0.99 to 1.08 of the tip, so it was not kept. Raw output: `tmp/bench/diag/`.
- Wire benchmark check: rounds 2 (old first) and 3 (new first) of `bench-bson` and `bench-toml` on `zerde-bench-old` and `zerde-bench-new` are done. Raw output: `tmp/bench/focus/`; ratios: `python3 tmp/bench/normalized.py tmp/bench/focus`.
  - toml large roundtrip: 0.831, 0.996, 1.023. No regression.
  - bson large parse: 0.965 (new first), 1.170 (old first), 1.071 (new first). The two full rounds before were old first: 1.158, 1.184. The side that runs second looks slower, so the order inflates or hides the ratio. Raw zerde medians are 73.0 ms old and 76.1 ms new, and their ranges overlap. A cost of a few percent is neither shown nor ruled out.

## Open

1. **bson large parse.** Deferred by the user to a later session. In round 3, `zig-bson` held level (1.344 against 1.346 s) while zerde was 7% slower (70.9 against 76.1 ms). The candidate is `typed.readIntOf` (`anyerror!T`), which replaces the inline int read; large BSON carries many integer fields. Recommended method: measure that read against the inline one directly rather than more full rounds. A full pinned run, `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast`, takes about 16 minutes, mostly the `zig-bson` rows. Add a `bench/BSON.md` entry only if a change moves the benchmark.
2. The big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has not run. The user chose not to run it under qemu.
3. **CBOR profile options** on `feat/cbor-profile-options` (tip `a532cb2`, reviewed). Not merged: the user wants new code kept off `feat/deterministic-cbor` (still at `93da791`).
4. **Tag-55799 key fix and the adversarial-review fixes** on `fix/cbor-struct-key-self-described` (tip `abad032`), stacked on `feat/cbor-profile-options`; the main checkout is on this branch. Reviewed (approved at `8fdc6a2`; `abad032` changes one README sentence). The user chose to document the two-fault `Raw` case in the resumable read.
5. **Deferred until the user asks:** the full `python3 tests/mutants.py` run on `abad032` (about 4 hours; `--check` passes, 884 mutants, 0 stale, each new mutant run by index and killed), and `taskset -c 3 zig build bench-cbor -Doptimize=ReleaseFast`, base `a532cb2` against the tip, rotated rounds with `zbor` as control (`lookupKey` is on the parse path; a `bench/CBOR.md` entry only if a row moves).
