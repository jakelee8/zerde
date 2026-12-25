# Structure: tests, build, fuzzing, documentation and CI

Design notes for deferred work on how the repository is laid out and checked. Each item states the problem with
evidence, a proposed design, the open questions, and the test that accepts it.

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

A CI fuzz run takes 10 minutes, the default of CIFuzz. Each finding is kept as a corpus file, so that it stays a regression test, as Go
keeps its own in `testdata/fuzz`.

**Open questions.** None.

**Acceptance.** Each oracle has a mutant it kills. A short `--fuzz` run in CI finds nothing on the tip.

## (e) CI

**Problem.** `.github/workflows/ci.yml` runs no mutant. It runs only `tests/mutants.py --check`, which checks that the
patterns are still in the source.

**Proposed design.** A weekly full `python3 tests/mutants.py` run on a clean checkout, which fails on a survivor. The job has a limit of 2 hours.

**Open questions.** How long the run takes on a CI runner. On a host with 24 threads and other work, a run takes some 30 minutes
with three workers.

**Acceptance.** The jobs run green on the tip. A deliberately surviving mutant fails the scheduled run.

## (f) Fewer tests

**Problem.** Some of the 1,000 tests check what another test or a corpus fixture checks too. Each type that only such a test uses costs compile time
and memory in every mode.

**Proposed design.** A test goes, or becomes a row in the table of another test, when it is trivial (it checks a constant, or a copy of the code's
own rule) or redundant (another test runs the same branch with inputs of the same class and checks as much). A test stays when it holds a premise on
std (`tests/std_premises.zig`), a limit, an error path, a law of ownership or memory, a defect that was found, or a promise of the documents that no
other test holds.

`kcov` finds the candidates: one run for each test, with a test runner that takes the index of a test, shows which lines of `src/` only that test
runs. It reads the debug info of the LLVM backend (`zig test -fllvm`) and not that of Zig's own backend. Equal lines are a reason to look and no
proof, because one line can hold more than one case.

**Acceptance.** For each deleted test that is not trivial, an edit of `src/` that a remaining test catches. Every mutant is killed, no line of `src/`
loses its coverage, and the four modes pass. The largest and the total compile memory of each mode are lower than before.

## (g) One control run for the mutants of one test

**Problem.** `tests/mutants.py` compiles the source without a mutant for each kill, so that the kill proves itself. 1,383 mutants have some 490
different killing tests, so two of three of these compiles repeat one.

**Proposed design.** A worker takes the mutants with the same hint as one group: each fails one time, then the control passes, then each fails again.
The second failures come from the compile cache.

It is worth its second order of runs: it saves about a third of the compiles, which is an estimate.

**Acceptance.** The same verdicts as without groups, in less processor time.
