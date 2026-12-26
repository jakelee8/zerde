# zerde

## Checks for a change

- The host is shared and short of memory: run each `zig build`, a benchmark too, and each mutant run as `tests/alone.sh COMMAND`. It waits for the command of any other checkout, and gives `zig build` half of the free memory.
- While you work, run the part of your change: `tests/alone.sh zig build test-NAME`. `zig build -l` lists the parts, and `test-root` holds the tests in `src/`. Put a test in the file of its feature, and split a file that the build refuses as too large.
- `.omp/signoff.json` lists the checks. The `commit` ones are for the last commit of a branch: the format, `python3 tests/mutants.py --check`, the tests in Debug with their fuzzing and leak tests, and the examples or the benchmark build when their files change.
- The `integration` ones take longer, and run one time, on the reviewed tip before you merge it: the tests in ReleaseSafe, in ReleaseFast and for x86-linux-musl, the native and wasm libraries, the examples, the transcoder and the benchmark build.
- An undefined value or a 32-bit length fails only in the `integration` checks. When your change can cause one, run the part of your change in that mode before the review.
- A new guard: add its mutant (the guard removed or weakened) to `tests/mutants.py`, and run `tests/alone.sh python3 tests/mutants.py INDEX` before you commit. It works on a copy. Commit the hints that it writes to `tests/mutant_kills.json`.
- Benchmarked code: the matching `zig build bench-<format> -Doptimize=ReleaseFast`, on a quiet host. `bench/README.md` describes the benchmark workflow.

## The package

- `build.zig` exports one module, `b.addModule("zerde")` over `src/root.zig`, and returns right after it when a consumer builds it (`!b.isRoot()`), so a consumer fetches no third-party code.
- `toml`, `zbor` and `zbench` stay `.lazy = true` in `build.zig.zon`, and its `.paths` lists only what the package needs.
- `src/` imports no third-party module and no path outside `src/`.

## Benchmarks

- Timing uses `zBench`. Keep the scenario workloads and the fairness policy stable; change them only when the change is about benchmark behavior.
- Each format's history is in `bench/<FORMAT>.md` (`BIN`, `BSON`, `BULK`, `CBOR`, `JSON`, `MEMORY`, `MSGPACK`, `TOML`, `WASM`, `WIRE`, `YAML`, `ZON`). Add an entry only for a change that moves a benchmark, newest first, under a heading `## YYYY-MM-DD - <hash>`.

## Corpus

- Round-trip fixtures live in `tests/corpus/<format>/` in canonical output form; the corpus tests are generated from them.
- Invalid-input fixtures live in `tests/corpus_invalid/<format>/`. Keep each minimal, specific to its format, and named by the failure it shows.
- Name a fixture by the feature it covers, such as `null.json`, `array_float.yaml` or `object_nested.bson`.

## Workflows and docs

`.github/workflows/ci.yml` builds the native and wasm libraries and runs the tests (also in ReleaseSafe, in ReleaseFast and for x86-linux-musl), `python3 tests/mutants.py --check`, the format check, the examples, the transcoder and `zig build bench-build`. `bench.yml` runs the benchmarks, and `release.yml` follows the release process and its tag conventions. When the Zig version, a build step or the release process changes, change the workflow that runs it, `.omp/signoff.json`, and `README.md`, `bench/README.md` and `CONTRIBUTING.md`, in the same commit.
