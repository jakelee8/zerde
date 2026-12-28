# Contributing

## Prerequisites

- Zig `0.17.0`
- Git

## Initial Setup

Clone the repository and enable the repo-local hooks path:

```sh
git config core.hooksPath .githooks
```

The pre-commit hook runs `zig fmt` on staged `.zig` files and re-stages them before the commit is created.

## Development Workflow

Run the test suite:

```sh
zig build test
```

Each part of it has a step of its own: `test-NAME` for a file `tests/NAME.zig`, `test-root` for the tests in `src/`, `test-FORMAT_corpus` for a corpus and
`test-compile-fail-NAME` for a source in `tests/compile_fail`. `zig build -l` lists them. `-Dtest-filter=TEXT` runs only the tests whose name contains the text:

```sh
zig build test-wire_layout_tests -Dtest-filter="a wire read"
```

A filter that no name contains runs nothing and passes.

Each file of tests covers one feature, which its first line names, and the build fails when a file has more than 48 KiB: split it. Each file is one compile. Its
memory depends on the types that its tests use, so `build.zig` states the most that one takes in each mode, and Zig runs only as many at once as fit the
memory of the host. A compile that takes more prints an error and does not fail: split its file too, or name it in `large` of `build.zig`. On a Linux host
that does other work, `tests/alone.sh` runs one command at a time over all checkouts of the repository, and gives it half of the free memory:

```sh
tests/alone.sh zig build test
```

Only a Debug build for the host has debug info, because it takes half the memory of an optimized compile. So a failure in another mode names its test and
shows no stack trace. Add `-Dstrip=false` and the filter of the test to see it.

The parts run in parallel, and the tests of one part in sequence. Put a test that takes more than a second in Debug into one of the `tests/slow_*.zig`
files. Put a helper that two files use into `tests/support.zig`.

A test goes, or becomes a row of another test, when it checks a constant or a copy of the code's own rule, or when another test runs the same branch with
inputs of the same class and checks as much, which an edit of `src/` that the other test catches shows. It stays when it holds a premise on std, a
limit, an error path, a law of ownership or memory, a defect that was found, or a promise of the documents that no other test holds.

Pass a read config as the format's `ReadConfig`, because each literal with a value of its own compiles a reader of its own, in every mode. A
`ReadConfig` names every limit, so a test of a limit that a config does not name passes a literal.

Compile the wasm examples:

```sh
zig build examples
```

Build the transcoder CLI:

```sh
zig build transcode
```

The examples in `examples/` cover both the native typed API across formats and
the `zerde.wasm` browser-style pointer+length interop path.

Run all benchmarks:

```sh
zig build bench -Doptimize=ReleaseFast
```

Run a single benchmark family:

```sh
zig build bench-bin -Doptimize=ReleaseFast
zig build bench-bulk -Doptimize=ReleaseFast
zig build bench-bson -Doptimize=ReleaseFast
zig build bench-memory -Doptimize=ReleaseFast
zig build bench-msgpack -Doptimize=ReleaseFast
zig build bench-json -Doptimize=ReleaseFast
zig build bench-zon -Doptimize=ReleaseFast
zig build bench-toml -Doptimize=ReleaseFast
zig build bench-cbor -Doptimize=ReleaseFast
zig build bench-yaml -Doptimize=ReleaseFast
zig build bench-wasm -Doptimize=ReleaseFast
zig build bench-wire -Doptimize=ReleaseFast
```

Benchmark workflow and benchmark-log conventions live in [bench/README.md](bench/README.md).
That file also defines benchmark fairness policy: time the full public usage path, including any mandatory intermediate-representation conversion required by a compared library.
The timing runner itself is built on `zBench`.
GitHub Actions mirrors this setup with `.github/workflows/ci.yml`, which runs `zig build test` in Debug on three
systems and in ReleaseSafe, in ReleaseFast and for a 32-bit target (`-Dtarget=x86-linux-musl`) on Linux, the mutant check
(`python3 tests/mutants.py --check`), the format check (`zig fmt --check`) and builds of the native library, wasm library, transcoder, examples and benchmark harness, and
`.github/workflows/bench.yml` for full per-format benchmark runs on `main` and
manual dispatches.
Tagged commits on `main` are published through `.github/workflows/release.yml`.

## Parse Diagnostics

Use `zerde.parseSliceWithDiagnostics(...)` or
`zerde.deserializeWithDiagnostics(...)` when you need error context that points
at a specific field path and input location.
`Diagnostic.detail` (`zerde.DiagnosticDetail`, `zerde.DiagnosticKind`) gives the
expected and found kind, the bounds or range, or the missing, duplicate or
unknown field; for JSON and CBOR a value's failure points at the value's first byte.

## Corpus Tests

A test that a format reads what another encoder writes holds the bytes of a real encoder. A comment names the encoder, its version and the call. The repository does not depend on the encoder.

Corpus-based roundtrip tests live in `tests/corpus/bin`, `tests/corpus/bson`, `tests/corpus/cbor`, `tests/corpus/json`, `tests/corpus/msgpack`, `tests/corpus/toml`, `tests/corpus/yaml`, and `tests/corpus/zon`.
Each fixture is treated as a canonical source file: parse it into a typed value, serialize it back out, and require an exact byte-for-byte match.
The corpora are feature-first, so fixture names should describe the wire shape being exercised rather than one shared app schema.

When adding fixtures:

- add the source file under `tests/corpus/<format>/`
- prefer feature names like `null.json`, `empty.toml`, `array_float.yaml`, `object_single.cbor`, `object_nested.bson`, `enum_field.msgpack`, `object_single.zon`, or `object_single.bin`
- keep the file in `zerde`'s canonical output form for that format and config
- use descriptive names so a failing generated test is easy to identify
- run `zig build test` after adding or changing corpus fixtures

Invalid-input hardening fixtures live in `tests/corpus_invalid/<format>`.
These seed the parser hardening tests and fuzz harnesses.

When adding invalid fixtures:

- prefer names that describe the failure shape, such as `wrong_type.json`, `truncated_array.toml`, `truncated_string.msgpack`, or `invalid_bool_tag.bin`
- keep them minimal and format-specific
- add fixtures for new supported formats and new failure modes when parser behavior changes

## Fuzzing And Hardening

`zig build test` also runs:

- property-style roundtrip fuzzing for the supported typed formats
- parser hardening fuzzers seeded from `tests/corpus_invalid/<format>`
- invalid-input tests that assert parse failure without leaks
- typed-layer behaviour tests for the formats that carry untrusted bodies (`tests/*_tests.zig`, a file for each feature): byte strings, unions, optional fields, integer keys, strict and lenient input, and duplicate keys
- compile-fail tests: each source in `tests/compile_fail` must fail to compile, with the error that its entry in the table in `build.zig` ends in. A compile error that a rule raises is tested there; a guard that only a runtime input reaches is tested in the file of its feature

`tests/mutants.py` removes or weakens one guard at a time and checks that `zig build test` fails. Add a mutant for each new guard, and run it before you commit: `python3 tests/mutants.py 12 13` runs the mutants with these indexes, and no index runs all. It works on copies in a directory of its own, `tmp/mutants-*`. Delete the one that a killed run left. As many workers run as half of the free memory holds at 2 GiB each, and at most six. One without a hint can go through every part, so after a change that drops many hints, first run `--missing` with some of the indexes at a time; `--missing` runs only the mutants that no run has killed, and the head of the script shows a line that caps a run. The exit status is 0 only when every mutant was killed. A run writes which test killed each mutant to `tests/mutant_kills.json`, which makes the next run faster. Commit that file. `python3 tests/mutants.py --check` lists the mutants whose pattern the source no longer contains, and those that are not legal Zig, which would fail without a test. CI runs it.

When changing parser behavior or adding a new format, keep the valid corpus,
invalid corpus, and fuzz coverage aligned.

## Commit Style

Use conventional commits.

Examples:

- `feat(toml): add typed TOML deserializer`
- `fix(json): avoid widening integers in the writer`
- `docs(bench): record JSON benchmark run`

## Before Opening a Change

- make sure `zig build test` passes, and `zig build test -Doptimize=ReleaseSafe`, `-Doptimize=ReleaseFast` and `-Dtarget=x86-linux-musl` when you changed code in `src/`: CI runs them, and undefined values and 32-bit lengths fail only there
- make sure `zig fmt --check build.zig src bin examples bench/*.zig tests/*.zig tests/compile_fail tests/jcs` passes
- run the relevant benchmark if you changed benchmarked code
- update the relevant docs when workflow or capabilities change
- put a change that breaks a caller under `### Breaking` in `CHANGELOG.md`, and remove the old name in the same change, without an alias
- keep corpus fixtures and corpus support code aligned when adding new roundtrip suites
- keep `AGENTS.md` current when repo conventions or contributor workflow change

## Releases

Cut releases from `main` with an annotated tag:

```sh
git tag -a 0.1.0 -m "0.1.0"
git push origin main --follow-tags
```

The release workflow only publishes tags whose commit is reachable from `main`.

The first release of this fork also changes `version` and `fingerprint` in `build.zig.zon`, and keeps the name `zerde`. Zig asks a fork of a maintained project for a fingerprint of its own. Until that release the fingerprint is that of the original.
