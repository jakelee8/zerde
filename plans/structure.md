# Structure: tests, build, fuzzing, documentation and CI

Design notes for deferred work on how the repository is laid out and checked. Each item states the problem with
evidence, a proposed design, the open questions, and the test that accepts it.

## (a) Split `tests/typed_tests.zig`

**Problem.** `tests/typed_tests.zig` is one file of about 14,100 lines and about 480 tests, in sections by feature. Only
the slowest tests are in files of their own (`tests/slow_*.zig`). A
change to one feature recompiles all of it, and two branches that add tests to it conflict.

**Proposed design.**

- First freeze copies of `docs/formats.md` and `tests/typed_tests.zig` under `bench/corpus/`, and point the `corpus_prose` and
  `corpus_code` benchmark inputs at them. The inputs of `bench-bulk` and `bench-wire` then stop
  changing with every edit.
- Split the file into one file per feature. The files share helpers through `tests/support.zig`, and one loop in `build.zig` registers them.
- The hints in `tests/mutant_kills.json` name the file of each killing test, so the split rewrites them (or a full mutant run does).

**Open questions.** Whether the shorter compile is worth the move. `tests/typed_tests.zig` compiles in about 12 s in Debug.

**Acceptance.** `zig build test` runs the same number of tests before and after. `python3 tests/mutants.py` kills every
mutant it killed before.

## (c) A shared fuzz layer

**Problem.** `tests/fuzz_tests.zig` seeds each format's parser from its invalid corpus, and `tests/property_tests.zig`
round-trips typed values. Every format has an entry point for `std.testing.fuzz`, but what each harness checks differs
by format.

**Proposed design.** `tests/fuzz_support.zig` with `fuzzReader(T, Format, cfgs, seeds)`:

- seeds from both `tests/corpus/<format>` and `tests/corpus_invalid/<format>`;
- oracles:
  - no crash and no leak;
  - read, then write, then read gives the same value;
  - for strict CBOR, accepted bytes re-encode to themselves;
  - canonicalize is idempotent, and `canonicalizeInto` equals `canonicalize`;
  - a resumable read at fuzzer-chosen cuts equals the whole read;
  - `wire.decode` agrees with the typed read;
  - strict acceptance implies lenient acceptance of the same value;
- runs over a flat struct, the fuzz document type, a union, integer keys, `SortedMap` and `Raw`.

Document `zig build test --fuzz` in `CONTRIBUTING.md`.

**Open questions.** How long a CI fuzz run may take. Whether findings are kept as corpus files.

**Acceptance.** Each oracle has a mutant it kills. A short `--fuzz` run in CI finds nothing on the tip.

## (e) CI

**Problem.** `.github/workflows/ci.yml` runs no mutant. It runs only `tests/mutants.py --check`, which checks that the
patterns are still in the source.

**Proposed design.** A scheduled full `python3 tests/mutants.py` run on a clean checkout, which fails on a survivor.

**Open questions.** The time budget of the scheduled mutant run. A mutant with a hint builds and runs one test, and the others at least `tests/typed_tests.zig`. The script
exits with 0 when a mutant survives, so the job has to read its lines or the script needs another exit status.

**Acceptance.** The jobs run green on the tip. A deliberately surviving mutant fails the scheduled run.

## (f) Where the tests live

**Problem.** The `test` block of `src/root.zig` imports a list of modules for their tests, while most
tests live in `tests/`. A new module's own tests run only if the module is added to that list.

**Proposed design.** Either state in `CONTRIBUTING.md` that tests live in `tests/` and keep the list for module-local
tests, or use `std.testing.refAllDecls` so no module is missed.

**Open questions.** Whether `refAllDecls` also compiles every public declaration in the wasm32 build.

**Acceptance.** A module added without a list entry still has its tests run.
