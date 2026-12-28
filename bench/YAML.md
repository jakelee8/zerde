# YAML Benchmark

This file is a running log of YAML benchmark results for `zerde` against `zig-yaml`.

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-yaml -Doptimize=ReleaseFast`

## Workload

Current harness uses a mixed nested YAML payload with One Piece-themed data:

- top-level scalars, enums, optionals, and fixed arrays
- a nested `metadata` struct
- a `routes` array of structs with strings, enums, integers, optionals, fixed float arrays, and bools
- a `ledgers` array of structs with signed and unsigned integers, floats, optionals, and fixed string arrays
- a `logs` array of structs with enums, bools, signed and unsigned integers, floats, optionals, and fixed arrays
- parse measured against one canonical YAML document per scenario

Current scenarios:

- `small`: `4` routes, `6` ledgers, `8` logs, `1_000_000` parse iterations, `1_000_000` write iterations, `1_000_000` roundtrip iterations
- `medium`: `24` routes, `96` ledgers, `4,500` logs, `1_000` parse iterations, `1_000` write iterations, `1_000` roundtrip iterations
- `large`: `64` routes, `512` ledgers, `450,000` logs, `100` parse iterations, `100` write iterations, `100` roundtrip iterations

The current large case produces a canonical YAML parse input of about `118.01 MiB`, with write outputs of about `126.45 MiB` for `zerde` and `118.01 MiB` for `zig-yaml`.

## 2026-12-28 - b097446

Changes since previous run: the reader takes what other YAML writers put out, and it keeps the open collections on stacks of its own in place of recursion. A parse takes 3% to 7% longer. The entry `5c78f7e` saw more processor cycles for the commits that brought the stacks, and its cause is not known. The writer finds the bytes to quote with a scan, and asks of the first character of a string whether it can be another scalar (`61dd8cb`), so a write takes 23% to 27% less. The control takes 2% to 3% less in most rows.

Base is `75ae4ff`; tip is `b097446`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench yaml`, base and tip in turn, at a load average between 1 and 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 logs in place of 450,000. Compare the figures only with each other. The `zig-yaml` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 10,420 | 11,170 | 1.07 |
| small | parse zig-yaml | 18,791 | 18,400 | 0.98 |
| small | write zerde | 3,550 | 2,591 | 0.73 |
| small | write zig-yaml | 28,811 | 28,640 | 0.99 |
| small | roundtrip zerde | 14,700 | 14,280 | 0.97 |
| small | roundtrip zig-yaml | 48,561 | 47,801 | 0.98 |
| medium | parse zerde | 3,312,889 | 3,515,874 | 1.06 |
| medium | parse zig-yaml | 7,511,496 | 7,369,044 | 0.98 |
| medium | write zerde | 932,910 | 715,335 | 0.77 |
| medium | write zig-yaml | 4,690,748 | 4,581,965 | 0.98 |
| medium | roundtrip zerde | 4,336,020 | 4,309,699 | 0.99 |
| medium | roundtrip zig-yaml | 12,930,660 | 12,709,475 | 0.98 |
| large | parse zerde | 85,555,653 | 88,221,344 | 1.03 |
| large | parse zig-yaml | 200,647,580 | 195,030,742 | 0.97 |
| large | write zerde | 20,799,793 | 16,016,834 | 0.77 |
| large | write zig-yaml | 119,550,191 | 116,080,644 | 0.97 |
| large | roundtrip zerde | 106,003,098 | 104,404,762 | 0.98 |
| large | roundtrip zig-yaml | 312,639,784 | 305,904,743 | 0.98 |

## 2026-12-25 - 5c78f7e

Changes since previous run: the parser keeps the open collections on stacks of its own in place of recursion, so a read of 128 containers takes 40 KiB of stack where it took 476 KiB, and a float is converted one time. A parse of the benchmark's documents, which `zig-yaml` writes as block mappings in sequences, counts about 0.5% more instructions, and writes count the same.

A parse of those documents also took more processor cycles than by `48f165a`, more than the instructions explain. The host was too busy to record a figure, so measure it on a quiet host. The cause is not known. The difference came with block collections and not with flow collections. Branch mispredictions, instruction cache misses and data TLB misses do not explain it, and neither do calls, `memset` or string instructions in the parser. Failed store forwarding rose, but a parser with all its block state in locals removed the difference only for sequences of one-entry mappings, with more instructions, and which functions are inline did not remove it. The alternative, recursion with the leaf steps kept out of the recursive frame, is rejected: it takes 216 KiB of stack for 128 block mappings, and the writer of a document chooses that depth.

Base is `48f165a`; tip is `5c78f7e`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. The host was at a load average above 14, so no time or cycle figure is recorded. The figures are user-mode instructions of one parse or write of the benchmark's types, counted by the processor, the lowest of 15 to 20 runs.

| Document | Row | Base | Tip | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small, 4 KB | parse | 262,759 | 262,579 | 1.00 |
| medium, 1.25 MB | parse | 83,267,912 | 83,713,432 | 1.01 |
| small, 4 KB | write | 90,582 | 90,260 | 1.00 |
| medium, 1.25 MB | write | 21,225,543 | 21,158,373 | 1.00 |
| `zerde`-written, 3 KB | parse | 252,967 | 249,500 | 0.99 |

## 2026-12-25 - 61dd8cb

Changes since previous run: the reader takes YAML scalars over more than one line, block scalars, flow mappings and flow collections over more than one line, and tells most text apart from the other scalars by its first character. A parse takes the time it took, and a write, which asks the same question of each string before it writes it plain, takes about a tenth less. The steps of the parse that each line of a block takes are inline, without which the parse counted 12% more instructions. `TOML` parses through the same tree and counts the same instructions.

Base is `ea30111`; tip is `61dd8cb`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zig build bench-yaml -Doptimize=ReleaseFast`, base and tip in turn, at a load average between 5 and 12. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, and the iterations were cut to 20,000 and 60. The large case needs more memory than the host gives a run, so it is not measured. Compare the figures only with each other.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 10,660 | 10,690 | 1.00 |
| small | write zerde | 3,750 | 3,300 | 0.88 |
| medium | parse zerde | 3,352,993 | 3,367,402 | 1.00 |
| medium | write zerde | 944,757 | 853,986 | 0.90 |

## 2026-12-25 - 75ae4ff

Changes since previous run: one pass over a scalar finds what makes it a float, only a string whose first byte can start a number is tested as one, and `max_items` bounds the tree. The large parse takes 11% less, for a cause that was not looked for, and the small and medium parse take up to 3% longer. Writes take 4% to 6% less, while the write of the control moved by up to 5%. The commit `b87a1b5` counted 2.9% fewer instructions for a write, so the rest is not explained. One of the three runs was disturbed: its medium write of the control took 29% longer for the tip than for the base.

Base is `309d39d`; tip is `75ae4ff`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench yaml`, base and tip in turn, each started at a load average below 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 logs in place of 450,000. Compare the figures only with each other. The `zig-yaml` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 10,150 | 10,440 | 1.03 |
| small | parse zig-yaml | 18,590 | 18,501 | 1.00 |
| small | write zerde | 3,690 | 3,540 | 0.96 |
| small | write zig-yaml | 28,710 | 28,821 | 1.00 |
| small | roundtrip zerde | 14,511 | 14,671 | 1.01 |
| small | roundtrip zig-yaml | 48,391 | 48,581 | 1.00 |
| medium | parse zerde | 3,314,991 | 3,318,932 | 1.00 |
| medium | parse zig-yaml | 7,546,690 | 7,545,540 | 1.00 |
| medium | write zerde | 975,448 | 922,468 | 0.95 |
| medium | write zig-yaml | 4,604,555 | 4,736,838 | 1.03 |
| medium | roundtrip zerde | 4,482,792 | 4,353,001 | 0.97 |
| medium | roundtrip zig-yaml | 12,983,360 | 13,095,383 | 1.01 |
| large | parse zerde | 97,308,050 | 86,398,229 | 0.89 |
| large | parse zig-yaml | 201,319,575 | 204,082,195 | 1.01 |
| large | write zerde | 21,998,877 | 20,787,215 | 0.94 |
| large | write zig-yaml | 117,339,120 | 123,267,940 | 1.05 |
| large | roundtrip zerde | 120,188,764 | 106,971,030 | 0.89 |
| large | roundtrip zig-yaml | 318,692,417 | 318,759,246 | 1.00 |

## 2026-12-22 - 3e20163

Changes since previous run: a new reader for a stated subset, which checks UTF-8 and control characters and refuses what it does not take, and a writer whose sequence items line up with their siblings. A parse takes up to 12% longer. A write takes 5% to 13% less, because a field's key is settled at compile time.

Base is `faf2ac7`; tip is `3e20163`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench yaml`, base and tip in turn, at a load average of about 1. The harness prints the mean, so for this entry `benchStatsFromResult` in `bench/common.zig` was changed to take the minimum, and the iterations were cut to 20,000, 60 and 4. Compare the figures only with each other. The `zig-yaml` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 10,200 | 10,250 | 1.00 |
| small | parse zig-yaml | 18,650 | 18,330 | 0.98 |
| small | write zerde | 4,231 | 3,670 | 0.87 |
| small | write zig-yaml | 28,720 | 28,471 | 0.99 |
| small | roundtrip zerde | 14,720 | 14,611 | 0.99 |
| small | roundtrip zig-yaml | 48,241 | 47,471 | 0.98 |
| medium | parse zerde | 3,094,965 | 3,360,291 | 1.09 |
| medium | parse zig-yaml | 7,398,091 | 7,349,148 | 0.99 |
| medium | write zerde | 1,024,515 | 969,904 | 0.95 |
| medium | write zig-yaml | 4,674,232 | 4,706,955 | 1.01 |
| medium | roundtrip zerde | 4,139,480 | 4,437,448 | 1.07 |
| medium | roundtrip zig-yaml | 12,998,841 | 12,818,102 | 0.99 |
| large | parse zerde | 392,628,084 | 438,150,228 | 1.12 |
| large | parse zig-yaml | 895,301,607 | 881,546,523 | 0.98 |
| large | write zerde | 102,696,978 | 96,800,922 | 0.94 |
| large | write zig-yaml | 528,349,118 | 527,794,925 | 1.00 |
| large | roundtrip zerde | 487,129,013 | 531,421,700 | 1.09 |
| large | roundtrip zig-yaml | 1,457,308,152 | 1,441,157,047 | 0.99 |

## 2026-12-14 - e3e5f9b

Environment of this entry: Linux 6.18 (WSL2), x86_64, Zig 0.17.1, `taskset -c 9 zig build bench-yaml -Doptimize=ReleaseFast`, built from this tree and from `95c8c96` and run one after the other on the same idle core. The earlier entries are from another machine, so only the two columns of this entry compare.

Changes since previous run:

- a float is written by `json.floatTextPointed` (shortest digits, with a point or an exponent: `2.0`, `1e+39`, `.inf`, `.nan`) where it was written by `{}`, so that it reads back as a float
- a plain scalar is classified by `classifyScalar`, which the writer's quoting test now shares (it tries hex integers and `.inf`/`.nan` before the float test)
- a YAML float node holds `{ value, out_of_range }`; an f32 or f64 field reads through `readFloat`

Each row is `95c8c96` then this commit, with zerde's time as a fraction of zig-yaml's time in the same run (the two libraries are not touched by the change, so the fraction removes the load of the machine).

| Operation | Scenario | zerde ns/op before | zerde ns/op after | zerde / zig-yaml before | zerde / zig-yaml after |
| --- | --- | ---: | ---: | ---: | ---: |
| parse | small | 9278 | 10440 | 0.479 | 0.490 |
| parse | medium | 3052047 | 3110645 | 0.387 | 0.391 |
| parse | large | 425381396 | 402625765 | 0.421 | 0.350 |
| write | small | 3688 | 4493 | 0.107 | 0.129 |
| write | medium | 877340 | 1048085 | 0.152 | 0.220 |
| write | large | 124723012 | 152463316 | 0.201 | 0.209 |
| roundtrip | small | 13656 | 15311 | 0.212 | 0.269 |
| roundtrip | medium | 4756277 | 4126736 | 0.328 | 0.311 |
| roundtrip | large | 534723536 | 540297503 | 0.132 | 0.352 |

### Notes

- Parse stays within the noise of the machine. Write is about 1.2x slower on small and medium: shortest-digit layout with a point costs more than `{}`, and a whole float now writes two more bytes (`2.0`).
- The write output of `zerde` is a few bytes longer for the same reason.

## 2026-04-21 - ced89d0

Changes since previous run:

- reran the YAML benchmark on current `HEAD` after the parse-path intermediate string copy removal work landed in other backends
- no YAML-specific serializer, deserializer, or workload changes landed in this commit
- this entry refreshes the YAML baseline for the current tree

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,196 B | 1000000 | 15721.25 | 254.54 | 31142.40 | 128.49 | `zerde` 1.98x faster |
| medium | 1,250,463 B | 1000 | 4823705.46 | 247.22 | 9409578.22 | 126.74 | `zerde` 1.95x faster |
| large | 123,747,473 B | 100 | 493036764.21 | 239.36 | 979227316.26 | 120.52 | `zerde` 1.99x faster |

### Write

| Scenario | zerde Size | zig-yaml Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,670 B | 4,196 B | 1000000 | 6000.50 | 742.21 | 17373.40 | 230.33 | `zerde` 2.90x faster |
| medium | 1,343,451 B | 1,250,463 B | 1000 | 1500090.58 | 854.09 | 3757412.70 | 317.38 | `zerde` 2.50x faster |
| large | 132,592,435 B | 123,747,473 B | 100 | 147209265.01 | 858.98 | 374259243.73 | 315.33 | `zerde` 2.54x faster |

### Roundtrip

| Scenario | zerde Size | zig-yaml Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,670 B | 4,196 B | 1000000 | 21961.66 | 405.58 | 49136.01 | 162.88 | `zerde` 2.24x faster |
| medium | 1,343,451 B | 1,250,463 B | 1000 | 6416305.18 | 399.36 | 13381528.82 | 178.24 | `zerde` 2.09x faster |
| large | 132,592,435 B | 123,747,473 B | 100 | 628870915.84 | 402.15 | 1379585104.58 | 171.09 | `zerde` 2.19x faster |

### Notes

- YAML stays in the same performance band as the previous recorded run, with `zerde` ahead on parse, write, and roundtrip throughout.
- `zerde` still emits a larger YAML document than the baseline on this workload and still wins comfortably on write throughput.

## 2026-04-20 - 2fa5c8e

Changes since previous run:

- added the first YAML benchmark harness and `bench-yaml` build step
- added a YAML-specific mixed payload that both libraries accept cleanly
- parse measures `zerde` against `zig-yaml` on the same canonical YAML document per scenario
- the `zig-yaml` parse timing includes `Yaml.load(...)` because that document-load step is part of its public typed parse path
- write and roundtrip use each library's own emitted byte count because the two serializers do not produce the exact same YAML text

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,196 B | 1000000 | 15459.57 | 258.84 | 30094.87 | 132.97 | `zerde` 1.95x faster |
| medium | 1,250,463 B | 1000 | 4729527.50 | 252.15 | 9393257.96 | 126.96 | `zerde` 1.99x faster |
| large | 123,747,473 B | 100 | 472460584.59 | 249.79 | 974604162.50 | 121.09 | `zerde` 2.06x faster |

### Write

| Scenario | zerde Size | zig-yaml Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,670 B | 4,196 B | 1000000 | 5908.06 | 753.83 | 17363.47 | 230.46 | `zerde` 2.94x faster |
| medium | 1,343,451 B | 1,250,463 B | 1000 | 1496411.29 | 856.19 | 3642810.92 | 327.37 | `zerde` 2.43x faster |
| large | 132,592,435 B | 123,747,473 B | 100 | 147383087.92 | 857.97 | 368890573.33 | 319.92 | `zerde` 2.50x faster |

### Roundtrip

| Scenario | zerde Size | zig-yaml Size | Iterations | zerde ns/op | zerde MiB/s | zig-yaml ns/op | zig-yaml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 4,670 B | 4,196 B | 1000000 | 21712.98 | 410.23 | 48248.86 | 165.87 | `zerde` 2.22x faster |
| medium | 1,343,451 B | 1,250,463 B | 1000 | 6309396.54 | 406.13 | 13186909.79 | 180.87 | `zerde` 2.09x faster |
| large | 132,592,435 B | 123,747,473 B | 100 | 621515895.42 | 406.91 | 1367030772.08 | 172.66 | `zerde` 2.20x faster |

### Notes

- `zerde` wins YAML parse, write, and roundtrip in all three scenarios in the first recorded run.
- `zerde` emits a larger YAML document on this workload, but still stays well ahead on write throughput.
- The biggest baseline cost is on parse and roundtrip, where document loading plus typed mapping remains significantly slower than `zerde`'s direct typed path.
