# TOML Benchmark

This file is a running log of TOML benchmark results for `zerde` against [`sam701/zig-toml`](https://github.com/sam701/zig-toml).

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-toml -Doptimize=ReleaseFast`

## Workload

Current harness, starting at `8ba2955`, uses a nested columnar payload on a shared TOML subset with:

- top-level scalars, enums, optionals, and fixed arrays
- a nested `metadata` table
- a nested `endpoints` table with arrays of strings, enums, integers, floats, and bools
- a nested `metrics` table with arrays of strings, enums, signed integers, unsigned integers, floats, and fixed string arrays
- a nested `events` table with arrays of strings, enums, signed integers, unsigned integers, floats, bools, and fixed arrays
- parse and write both measured against one canonical TOML document per scenario

Why columnar instead of row-oriented arrays-of-tables:

- `zerde` and `zig-toml` both serialize this shape cleanly and at large sizes
- `zig-toml` does not support slice fields in serialization
- the two libraries do not agree on the representation of pointer-to-array struct fields, so that shape is not a fair apples-to-apples benchmark
- the payload avoids byte-slice columns because both serializers map `[]u8` as strings, which is not a good shared benchmark shape for numeric arrays

Current scenarios:

- `small`: `4` endpoints, `6` metrics, `8` events, `1_000_000` parse iterations, `1_000_000` write iterations, `1_000_000` roundtrip iterations
- `medium`: `24` endpoints, `96` metrics, `4,500` events, `1_000` parse iterations, `1_000` write iterations, `1_000` roundtrip iterations
- `large`: `64` endpoints, `512` metrics, `450,000` events, `100` parse iterations, `100` write iterations, `100` roundtrip iterations

The current large case produces a canonical parse input of about `68.89 MiB`, with write outputs of about `68.89 MiB` for `zerde` and `70.60 MiB` for `zig-toml`.

Runs before `8ba2955` used the older write-only harness, so the new parse numbers are not comparable to those entries.

## 2026-12-28 - b097446

Changes since previous run: the writer finds escapes with a scan and puts integers, floats and constant texts straight into the buffer of the program's writer, so a write takes 29% to 32% less. A float is read one time, from its text to the type that the read asks for, and an array takes the room of several items when the next one is a scalar, so a parse takes 4% to 5% less. The parse and the write of the control are within 2%.

Base is `75ae4ff`; tip is `b097446`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench toml`, base and tip in turn, at a load average between 1 and 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 events in place of 450,000. Compare the figures only with each other. The `zig-toml` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 7,300 | 6,980 | 0.96 |
| small | parse zig-toml | 24,661 | 24,360 | 0.99 |
| small | write zerde | 2,530 | 1,800 | 0.71 |
| small | write zig-toml | 6,950 | 6,950 | 1.00 |
| small | roundtrip zerde | 9,990 | 8,930 | 0.89 |
| small | roundtrip zig-toml | 31,961 | 32,830 | 1.03 |
| medium | parse zerde | 1,580,423 | 1,515,222 | 0.96 |
| medium | parse zig-toml | 2,944,391 | 2,944,852 | 1.00 |
| medium | write zerde | 514,051 | 349,928 | 0.68 |
| medium | write zig-toml | 469,880 | 473,119 | 1.01 |
| medium | roundtrip zerde | 2,108,094 | 1,877,740 | 0.89 |
| medium | roundtrip zig-toml | 3,470,392 | 3,493,213 | 1.01 |
| large | parse zerde | 37,229,486 | 35,644,083 | 0.96 |
| large | parse zig-toml | 76,032,213 | 76,135,985 | 1.00 |
| large | write zerde | 11,616,042 | 7,855,824 | 0.68 |
| large | write zig-toml | 10,460,169 | 10,412,778 | 1.00 |
| large | roundtrip zerde | 49,009,160 | 43,888,824 | 0.90 |
| large | roundtrip zig-toml | 86,868,499 | 86,595,523 | 1.00 |

## 2026-12-25 - 45cfaca

Changes since previous run: a float is converted one time, from its text to the type that the read asks for. A parse of the two smaller documents counts 3% to 4% fewer instructions than by `48f165a`, and writes count the same.

Base is `48f165a`; tip is `45cfaca`. `309d39d`, the parser before the reader's last extension, is the reference. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. The host was at a load average above 14, so no time or cycle figure is recorded. The figures are user-mode instructions of one parse into the benchmark's types, counted by the processor, the lowest of 20 runs.

| Document | `309d39d` | Base | Tip | Tip / base |
| --- | ---: | ---: | ---: | ---: |
| small, 3 KB | 177,981 | 189,040 | 181,396 | 0.96 |
| medium, 0.7 MB | 41,781,395 | 44,200,606 | 42,913,629 | 0.97 |

## 2026-12-25 - 75ae4ff

Changes since previous run: the reader takes TOML 1.1 except dates and times, which adds inline tables and the literal and multi-line strings, and its walk along a dotted path is new. `max_items` bounds its tree. A parse takes 9% to 10% longer, because the parser converted each float to `f64` and the read converted its text again for a field of another width, such as `f32`. For a document of some 4 KB with few `f32` fields, the processor counted 263,356 user-mode instructions for a parse by the base and 263,928 by the tip, 0.2% more; that count does not hold for a document with many. Writes are level.

Base is `309d39d`; tip is `75ae4ff`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench toml`, base and tip in turn, each started at a load average below 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 events in place of 450,000. Compare the figures only with each other. The `zig-toml` rows are the control. The `zig-toml` write moved by up to 7% although its code did not change, so the place of code in the binary can account for a difference of that size.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 6,710 | 7,360 | 1.10 |
| small | parse zig-toml | 24,000 | 24,481 | 1.02 |
| small | write zerde | 2,550 | 2,510 | 0.98 |
| small | write zig-toml | 6,900 | 7,091 | 1.03 |
| small | roundtrip zerde | 9,410 | 10,010 | 1.06 |
| small | roundtrip zig-toml | 31,551 | 32,021 | 1.01 |
| medium | parse zerde | 1,439,776 | 1,574,939 | 1.09 |
| medium | parse zig-toml | 2,968,644 | 2,971,085 | 1.00 |
| medium | write zerde | 510,369 | 508,700 | 1.00 |
| medium | write zig-toml | 438,648 | 469,509 | 1.07 |
| medium | roundtrip zerde | 1,973,847 | 2,110,760 | 1.07 |
| medium | roundtrip zig-toml | 3,530,666 | 3,523,216 | 1.00 |
| large | parse zerde | 33,956,659 | 37,397,873 | 1.10 |
| large | parse zig-toml | 77,757,889 | 77,379,733 | 1.00 |
| large | write zerde | 11,696,676 | 11,696,286 | 1.00 |
| large | write zig-toml | 10,113,330 | 10,533,805 | 1.04 |
| large | roundtrip zerde | 45,653,776 | 49,025,198 | 1.07 |
| large | roundtrip zig-toml | 88,294,984 | 87,628,432 | 0.99 |

## 2026-12-22 - 3e20163

Changes since previous run: the reader builds a document tree that is freed without recursion, checks the whole input as UTF-8, and refuses control characters and repeated or reopened tables; the writer checks text as UTF-8. A parse takes 3% to 8% longer and a write about 18%. An index threshold of 64 entries in place of 16 gave the same times.

Base is `faf2ac7`; tip is `3e20163`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench toml`, base and tip in turn, at a load average of about 1. The harness prints the mean, so for this entry `benchStatsFromResult` in `bench/common.zig` was changed to take the minimum, and the iterations were cut to 20,000, 60 and 4. Compare the figures only with each other. The `zig-toml` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 6,500 | 6,690 | 1.03 |
| small | parse zig-toml | 23,911 | 24,101 | 1.01 |
| small | write zerde | 2,310 | 2,720 | 1.18 |
| small | write zig-toml | 6,930 | 6,900 | 1.00 |
| small | roundtrip zerde | 8,860 | 9,560 | 1.08 |
| small | roundtrip zig-toml | 32,030 | 31,991 | 1.00 |
| medium | parse zerde | 1,354,404 | 1,428,964 | 1.06 |
| medium | parse zig-toml | 2,912,530 | 2,935,791 | 1.01 |
| medium | write zerde | 457,691 | 541,653 | 1.18 |
| medium | write zig-toml | 471,202 | 470,351 | 1.00 |
| medium | roundtrip zerde | 1,820,034 | 2,004,500 | 1.10 |
| medium | roundtrip zig-toml | 3,478,475 | 3,477,775 | 1.00 |
| large | parse zerde | 142,783,346 | 154,030,191 | 1.08 |
| large | parse zig-toml | 297,037,893 | 296,872,151 | 1.00 |
| large | write zerde | 46,336,747 | 55,190,024 | 1.19 |
| large | write zig-toml | 47,103,216 | 47,070,556 | 1.00 |
| large | roundtrip zerde | 188,689,070 | 209,969,866 | 1.11 |
| large | roundtrip zig-toml | 343,859,960 | 344,220,168 | 1.00 |

## 2026-12-14 - e3e5f9b

Environment of this entry: Linux 6.18 (WSL2), x86_64, Zig 0.17.1, `taskset -c 9 zig build bench-toml -Doptimize=ReleaseFast`, built from this tree and from `95c8c96` and run one after the other on the same idle core. The earlier entries are from another machine, so only the two columns of this entry compare.

Changes since previous run:

- a float is written by `json.floatTextPointed` (shortest digits, with a point or an exponent: `2.0`, `1e+39`) where it was written by `{d}`, so that it reads back as a float
- the number reader is the TOML 1.0 grammar (`_`, `inf`, `nan`, `0x`/`0o`/`0b`); a TOML float node holds `{ value, out_of_range }`; an f32 or f64 field reads through `readFloat`

Each row is `95c8c96` then this commit, with zerde's time as a fraction of zig-toml's time in the same run (the two libraries are not touched by the change, so the fraction removes the load of the machine).

| Operation | Scenario | zerde ns/op before | zerde ns/op after | zerde / zig-toml before | zerde / zig-toml after |
| --- | --- | ---: | ---: | ---: | ---: |
| parse | small | 6615 | 6613 | 0.222 | 0.224 |
| parse | medium | 1348209 | 1355657 | 0.449 | 0.448 |
| parse | large | 144618537 | 145257984 | 0.436 | 0.436 |
| write | small | 2262 | 2357 | 0.232 | 0.239 |
| write | medium | 444095 | 463320 | 0.944 | 1.001 |
| write | large | 44336445 | 46408024 | 0.979 | 1.031 |
| roundtrip | small | 8907 | 9136 | 0.216 | 0.223 |
| roundtrip | medium | 1785830 | 1833944 | 0.507 | 0.520 |
| roundtrip | large | 185181350 | 190779362 | 0.508 | 0.525 |

### Notes

- Parse is unchanged. Write is 3-6% slower for the same reason as YAML (a point or an exponent on every float).

## 2026-04-21 - ced89d0

Changes since previous run:

- reran the TOML benchmark on current `HEAD` after the parse-path intermediate string copy removal work landed in other backends
- no TOML-specific wire-format or typed-path changes landed in this commit
- this entry refreshes the TOML baseline for the current tree

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8597.76 | 327.22 | 18975.49 | 148.26 | `zerde` 2.21x faster |
| medium | 728,766 B | 1000 | 1998805.26 | 347.71 | 3297963.75 | 210.74 | `zerde` 1.65x faster |
| large | 72,232,635 B | 100 | 198663487.48 | 346.75 | 322771161.61 | 213.42 | `zerde` 1.62x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 3541.28 | 794.44 | 6386.07 | 455.48 | `zerde` 1.80x faster |
| medium | 728,766 B | 747,054 B | 1000 | 742608.72 | 935.90 | 805043.25 | 884.98 | `zerde` 1.08x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 72856941.22 | 945.50 | 78841747.45 | 895.52 | `zerde` 1.08x faster |

### Roundtrip

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 12017.71 | 468.20 | 24888.75 | 233.74 | `zerde` 2.07x faster |
| medium | 728,766 B | 747,054 B | 1000 | 2745689.25 | 506.25 | 4167973.60 | 341.87 | `zerde` 1.52x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 270595018.74 | 509.15 | 404067933.73 | 349.47 | `zerde` 1.49x faster |

### Notes

- Results stayed close to the previous TOML run, which is what we want from a non-TOML-specific parser cleanup elsewhere in the codebase.
- `zerde` remains ahead on parse, write, and roundtrip in all three scenarios.

## 2026-04-21 - 0c7bb78

Changes since previous run:

- added `toml.parseSliceAliased(...)` and `toml.parseSliceAliasedWith(...)`
- kept `parseSlice(...)` as the owning typed edge, so ordinary typed TOML parse still copies strings into the returned value
- moved the TOML document index closer to zero-copy by reusing parsed key tokens instead of always duplicating key bytes
- fixed escaped TOML string builder ownership on the OOM/error path

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8565.32 | 328.46 | 19050.46 | 147.68 | `zerde` 2.22x faster |
| medium | 728,766 B | 1000 | 1917786.27 | 362.40 | 3366152.19 | 206.47 | `zerde` 1.76x faster |
| large | 72,232,635 B | 100 | 191282341.24 | 360.13 | 326877353.38 | 210.74 | `zerde` 1.71x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 3505.67 | 802.51 | 6462.72 | 450.07 | `zerde` 1.84x faster |
| medium | 728,766 B | 747,054 B | 1000 | 747848.55 | 929.34 | 812701.48 | 876.64 | `zerde` 1.09x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 73405649.54 | 938.43 | 78946558.38 | 894.33 | `zerde` 1.08x faster |

### Roundtrip

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 11938.62 | 471.30 | 24975.90 | 232.92 | `zerde` 2.09x faster |
| medium | 728,766 B | 747,054 B | 1000 | 2675256.50 | 519.58 | 4237270.04 | 336.28 | `zerde` 1.58x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 265395077.53 | 519.12 | 410244464.56 | 344.21 | `zerde` 1.55x faster |

### Notes

- This pass was about parse memory behavior, not a new TOML wire format or a benchmark-specific shortcut.
- Medium and large write and roundtrip improved a bit, while parse stayed in roughly the same range as the previous top run.

## 2026-04-20 - 102c8eb

Changes since previous run:

- preserved enum type information into the TOML backend so enum values no longer go through the generic string path
- specialized quoted enum emission for both scalar fields and inline arrays
- reduced per-element overhead again in the large columnar arrays dominated by enums and scalar values

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8194.18 | 343.33 | 18507.01 | 152.01 | `zerde` 2.26x faster |
| medium | 728,766 B | 1000 | 1937601.13 | 358.69 | 3453429.42 | 201.25 | `zerde` 1.78x faster |
| large | 72,232,635 B | 100 | 190880997.91 | 360.89 | 340876375.83 | 202.09 | `zerde` 1.79x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 3326.43 | 845.75 | 6327.49 | 459.69 | `zerde` 1.90x faster |
| medium | 728,766 B | 747,054 B | 1000 | 793043.75 | 876.38 | 881136.00 | 808.55 | `zerde` 1.11x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 78872590.42 | 873.39 | 87011245.42 | 811.44 | `zerde` 1.10x faster |

### Roundtrip

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 11621.15 | 484.18 | 27073.73 | 214.87 | `zerde` 2.33x faster |
| medium | 728,766 B | 747,054 B | 1000 | 2674676.63 | 519.69 | 4380012.67 | 325.32 | `zerde` 1.64x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 267133226.25 | 515.75 | 426886360.83 | 330.79 | `zerde` 1.60x faster |

### Notes

- This run turns the TOML write lead from a near tie into a clearer win on medium and large payloads.
- The biggest remaining throughput cost is now plain scalar formatting and raw string emission rather than dispatch overhead inside inline arrays.

## 2026-04-20 - 48da477

Changes since previous run:

- switched TOML basic-string emission to chunked escape scanning instead of byte-at-a-time writes
- added a format-level inline sequence fast path so TOML can serialize scalar-heavy arrays without bouncing through the generic per-item typed callback path
- specialized inline sequence emission for bools, integers, floats, enums, strings, and nested inline arrays
- expanded TOML basic-string escaping to cover control bytes while keeping the streaming writer architecture

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8515.16 | 330.39 | 20271.41 | 138.78 | `zerde` 2.38x faster |
| medium | 728,766 B | 1000 | 1916525.88 | 362.64 | 3360138.42 | 206.84 | `zerde` 1.75x faster |
| large | 72,232,635 B | 100 | 181566105.84 | 379.40 | 327786710.00 | 210.16 | `zerde` 1.81x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 3575.03 | 786.94 | 6712.09 | 433.35 | `zerde` 1.88x faster |
| medium | 728,766 B | 747,054 B | 1000 | 838778.58 | 828.59 | 844664.63 | 843.47 | `zerde` 0.7% faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 82111884.17 | 838.93 | 82259511.25 | 858.31 | `zerde` 0.2% faster |

### Roundtrip

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 12277.72 | 458.28 | 27295.52 | 213.13 | `zerde` 2.22x faster |
| medium | 728,766 B | 747,054 B | 1000 | 2696033.00 | 515.58 | 4241899.21 | 335.91 | `zerde` 1.57x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 262820705.42 | 524.21 | 409655304.58 | 344.70 | `zerde` 1.56x faster |

### Notes

- This is the first recorded run where `zerde` wins TOML write on all three scenarios, though the medium and large wins are still narrow.
- The main win came from faster string scanning and lower overhead in inline sequence emission, not from changing the benchmark shape or adding format-specific shortcuts for this workload.

## 2026-04-20 - b9b03f2

Changes since previous run:

- added end-to-end TOML roundtrip benchmarks
- roundtrip now validates `typed -> bytes -> typed` correctness once per scenario before entering the timed loop
- parse, write, and roundtrip all continue to run on the shared TOML subset accepted by both libraries

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8213.13 | 342.54 | 18978.32 | 148.24 | `zerde` 2.31x faster |
| medium | 728,766 B | 1000 | 1854068.58 | 374.85 | 3351989.29 | 207.34 | `zerde` 1.81x faster |
| large | 72,232,635 B | 100 | 182912285.42 | 376.61 | 327952118.33 | 210.05 | `zerde` 1.79x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 3994.45 | 704.31 | 6355.43 | 457.67 | `zerde` 1.59x faster |
| medium | 728,766 B | 747,054 B | 1000 | 949205.17 | 732.20 | 830005.38 | 858.36 | `zig-toml` 1.14x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 92975430.41 | 740.91 | 80711253.75 | 874.77 | `zig-toml` 1.15x faster |

### Roundtrip

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 12376.90 | 454.61 | 25941.57 | 224.25 | `zerde` 2.10x faster |
| medium | 728,766 B | 747,054 B | 1000 | 2803547.71 | 495.80 | 4255314.88 | 334.85 | `zerde` 1.52x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 274027020.83 | 502.77 | 404140020.83 | 349.40 | `zerde` 1.47x faster |

### Notes

- `zerde` still loses TOML write throughput on the medium and large scenarios, but the read advantage is large enough that full roundtrip stays ahead in all three cases.
- Roundtrip correctness is checked once before timing for each scenario so the measured numbers stay focused on serialization and deserialization work.

## 2026-04-20 - 8ba2955

Changes since previous run:

- added TOML parse benchmarks against `zig-toml`
- switched the TOML benchmark to a shared parse+write workload
- changed the `retries` column from a byte slice to integer counts so the canonical TOML stays valid for both libraries

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 1000000 | 8196.32 | 343.24 | 19225.35 | 146.33 | `zerde` 2.35x faster |
| medium | 728,766 B | 1000 | 1807772.17 | 384.45 | 3276471.04 | 212.12 | `zerde` 1.81x faster |
| large | 72,232,635 B | 100 | 174376910.83 | 395.04 | 322422231.67 | 213.65 | `zerde` 1.85x faster |

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,950 B | 3,050 B | 1000000 | 4025.18 | 698.93 | 6722.98 | 432.65 | `zerde` 1.67x faster |
| medium | 728,766 B | 747,054 B | 1000 | 937816.13 | 741.09 | 840051.33 | 848.10 | `zig-toml` 1.12x faster |
| large | 72,232,635 B | 74,033,835 B | 100 | 91210099.17 | 755.25 | 79092874.58 | 892.67 | `zig-toml` 1.15x faster |

### Notes

- `zerde` is ahead on TOML parse in all three scenarios on the shared subset benchmark.
- `zerde` still wins TOML write on the small payload, while `zig-toml` keeps a medium and large write advantage.
- Parse throughput is measured against one canonical TOML input per scenario so both libraries consume the same bytes.

## 2026-04-20 - cd59eb1

Changes since previous run:

- added `zig-toml` as a benchmark dependency
- added a dedicated TOML serializer benchmark and a `bench-toml` build step
- fixed `zerde`'s TOML arrays-of-tables state tracking so nested fields no longer clobber the outer table-array context

### Write

| Scenario | zerde Size | zig-toml Size | Iterations | zerde ns/op | zerde MiB/s | zig-toml ns/op | zig-toml MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,939 B | 3,037 B | 1000000 | 4073.12 | 688.13 | 6580.97 | 440.10 | `zerde` 1.62x faster |
| medium | 727,571 B | 745,857 B | 1000 | 945424.92 | 733.92 | 830189.38 | 856.80 | `zig-toml` 1.14x faster |
| large | 72,119,881 B | 73,921,079 B | 100 | 92861007.50 | 740.66 | 81907176.67 | 860.69 | `zig-toml` 1.13x faster |

### Notes

- `zerde` wins clearly on the small payload, while `zig-toml` pulls ahead by about `13-14%` on the medium and large payloads.
- Output sizes differ slightly because the serializers make different formatting choices, so throughput is reported against each library's own emitted byte count.
- This benchmark is still serialize-only. TOML parse benchmarks are the next step now that `zerde` has a TOML deserializer.
