# ZON Benchmark

This file is a running log of ZON benchmark results for `zerde` against Zig's `std.zon`.

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-zon -Doptimize=ReleaseFast`

## Workload

Current harness, starting at `3b08153`, uses the repo's mixed nested payload with:

- top-level scalars, enums, optionals, and fixed arrays
- a nested `metadata` struct with a renamed `publicURL` field
- an `endpoints` array of structs with bools, enums, optionals, and fixed float arrays
- a `metrics` array of structs with signed and unsigned integers, floats, optionals, and fixed string arrays
- an `events` array of structs with enums, bools, signed and unsigned integers, floats, optionals, and fixed arrays
- parse measured against each library's own canonical ZON output because the compared payload types do not share the same field-renaming metadata

Current scenarios:

- `small`: `4` endpoints, `6` metrics, `8` events, `1_000_000` parse iterations, `1_000_000` write iterations, `1_000_000` roundtrip iterations
- `medium`: `24` endpoints, `96` metrics, `4,500` events, `1_000` parse iterations, `1_000` write iterations, `1_000` roundtrip iterations
- `large`: `64` endpoints, `512` metrics, `450,000` events, `100` parse iterations, `100` write iterations, `100` roundtrip iterations

The current large case produces a canonical parse input of about `102.85 MiB` for `zerde`, with write outputs of about `102.85 MiB` for `zerde` and `114.44 MiB` for `std.zon`.

## 2026-12-28 - b097446

Changes since previous run: the writer spells a string literal itself, with the bytes that std writes, in place of a call for each byte. A write takes 11% to 15% less. Parses are level.

Base is `75ae4ff`; tip is `b097446`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench zon`, base and tip in turn, at a load average between 1 and 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 events in place of 450,000. Compare the figures only with each other. The `std.zon` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 32,561 | 32,901 | 1.01 |
| small | parse std.zon | 30,341 | 30,201 | 1.00 |
| small | write zerde | 5,010 | 4,280 | 0.85 |
| small | write std.zon | 4,970 | 4,930 | 0.99 |
| small | roundtrip zerde | 38,191 | 37,621 | 0.99 |
| small | roundtrip std.zon | 35,510 | 35,541 | 1.00 |
| medium | parse zerde | 10,308,755 | 10,346,785 | 1.00 |
| medium | parse std.zon | 9,747,163 | 9,741,133 | 1.00 |
| medium | write zerde | 1,448,250 | 1,286,847 | 0.89 |
| medium | write std.zon | 1,400,449 | 1,400,419 | 1.00 |
| medium | roundtrip zerde | 11,786,516 | 11,607,941 | 0.98 |
| medium | roundtrip std.zon | 11,174,853 | 11,165,613 | 1.00 |
| large | parse zerde | 233,490,004 | 234,398,032 | 1.00 |
| large | parse std.zon | 235,407,654 | 234,726,981 | 1.00 |
| large | write zerde | 32,459,958 | 28,602,395 | 0.88 |
| large | write std.zon | 31,707,300 | 31,559,557 | 1.00 |
| large | roundtrip zerde | 266,180,645 | 262,517,989 | 0.99 |
| large | roundtrip std.zon | 265,173,674 | 264,788,266 | 1.00 |

## 2026-12-25 - 75ae4ff

Changes since previous run: the reader checks and walks Zig's syntax tree itself, in place of `std.zig.ZonGen`, whose cost an input could choose. A parse takes 5% to 11% longer. A count of instructions put the cost of the check at 8% for a document of some 4 KB. Writes are level.

Base is `309d39d`; tip is `75ae4ff`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench zon`, base and tip in turn, each started at a load average below 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 events in place of 450,000. Compare the figures only with each other. The `std.zon` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 31,321 | 32,781 | 1.05 |
| small | parse std.zon | 29,781 | 30,170 | 1.01 |
| small | write zerde | 4,970 | 4,960 | 1.00 |
| small | write std.zon | 4,970 | 4,940 | 0.99 |
| small | roundtrip zerde | 36,620 | 38,121 | 1.04 |
| small | roundtrip std.zon | 35,211 | 35,511 | 1.01 |
| medium | parse zerde | 9,345,893 | 10,385,293 | 1.11 |
| medium | parse std.zon | 9,841,933 | 9,956,675 | 1.01 |
| medium | write zerde | 1,413,446 | 1,397,366 | 0.99 |
| medium | write std.zon | 1,405,056 | 1,400,165 | 1.00 |
| medium | roundtrip zerde | 10,822,530 | 11,858,528 | 1.10 |
| medium | roundtrip std.zon | 11,341,639 | 11,393,490 | 1.00 |
| large | parse zerde | 213,962,699 | 233,430,771 | 1.09 |
| large | parse std.zon | 234,435,308 | 235,889,179 | 1.01 |
| large | write zerde | 31,646,626 | 30,857,962 | 0.98 |
| large | write std.zon | 31,534,483 | 31,718,058 | 1.01 |
| large | roundtrip zerde | 243,945,244 | 263,998,548 | 1.08 |
| large | roundtrip std.zon | 264,065,837 | 264,951,594 | 1.00 |

## 2026-12-22 - 3e20163

Changes since previous run: the reader checks the input as UTF-8 and runs Zig's tokenizer over it before the parser, which has no limit on its recursion. A parse takes 19% longer; a build without that pass was as fast as the base. Writes are unchanged.

Base is `faf2ac7`; tip is `3e20163`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench zon`, base and tip in turn, at a load average of about 1. The harness prints the mean, so for this entry `benchStatsFromResult` in `bench/common.zig` was changed to take the minimum, and the iterations were cut to 20,000, 60 and 4. Compare the figures only with each other. The `std.zon` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 26,531 | 31,591 | 1.19 |
| small | parse std.zon | 29,990 | 30,420 | 1.01 |
| small | write zerde | 4,940 | 4,920 | 1.00 |
| small | write std.zon | 4,920 | 4,920 | 1.00 |
| small | roundtrip zerde | 32,051 | 36,911 | 1.15 |
| small | roundtrip std.zon | 35,361 | 35,571 | 1.01 |
| medium | parse zerde | 7,903,171 | 9,430,188 | 1.19 |
| medium | parse std.zon | 9,667,805 | 9,906,640 | 1.02 |
| medium | write zerde | 1,396,454 | 1,386,244 | 0.99 |
| medium | write std.zon | 1,390,504 | 1,391,110 | 1.00 |
| medium | roundtrip zerde | 9,309,505 | 10,845,696 | 1.17 |
| medium | roundtrip std.zon | 11,143,920 | 11,313,114 | 1.02 |
| large | parse zerde | 815,341,870 | 973,048,095 | 1.19 |
| large | parse std.zon | 1,042,091,982 | 1,069,817,501 | 1.03 |
| large | write zerde | 139,587,291 | 137,773,833 | 0.99 |
| large | write std.zon | 139,431,790 | 139,113,046 | 1.00 |
| large | roundtrip zerde | 956,881,895 | 1,113,274,323 | 1.16 |
| large | roundtrip std.zon | 1,182,499,553 | 1,203,083,162 | 1.02 |

## 2026-04-21 - 3b08153

Changes since previous run:

- added a first-class typed ZON backend built around Zig's own object notation
- added ZON corpus fixtures, typed tests, examples, wasm bridges, and transcoder support
- added ZON benchmarks against `std.zon`

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | std.zon ns/op | std.zon MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,732 B | 1000000 | 38200.90 | 93.17 | 45721.92 | 77.84 | `zerde` 1.20x faster |
| medium | 1,089,288 B | 1000 | 10792225.96 | 96.26 | 13921324.89 | 74.62 | `zerde` 1.29x faster |
| large | 107,850,184 B | 100 | 1071416287.07 | 96.00 | 1402286404.58 | 73.35 | `zerde` 1.31x faster |

### Write

| Scenario | zerde Size | std.zon Size | Iterations | zerde ns/op | zerde MiB/s | std.zon ns/op | std.zon MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,732 B | 4,005 B | 1000000 | 7647.03 | 465.42 | 8162.45 | 467.93 | `zerde` 1.07x faster |
| medium | 1,089,288 B | 1,210,845 B | 1000 | 2026715.85 | 512.57 | 2281109.62 | 506.22 | `zerde` 1.13x faster |
| large | 107,850,184 B | 120,000,241 B | 100 | 200320260.02 | 513.45 | 229143250.31 | 499.43 | `zerde` 1.14x faster |

### Roundtrip

| Scenario | zerde Size | std.zon Size | Iterations | zerde ns/op | zerde MiB/s | std.zon ns/op | std.zon MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,732 B | 4,005 B | 1000000 | 46703.18 | 152.41 | 53852.75 | 141.85 | `zerde` 1.15x faster |
| medium | 1,089,288 B | 1,210,845 B | 1000 | 12793225.58 | 162.40 | 16272721.43 | 141.92 | `zerde` 1.27x faster |
| large | 107,850,184 B | 120,000,241 B | 100 | 1267397702.17 | 162.31 | 1599566435.80 | 143.09 | `zerde` 1.26x faster |

### Notes

- The baseline parse path goes through `std.zon.parse.fromSliceAlloc(...)`, which requires a sentinel-terminated copy of the input, so that allocation is part of the measured public cost.
- `std.zon` emits a larger canonical document on this workload, so write and roundtrip throughput use each library's own output byte count.
