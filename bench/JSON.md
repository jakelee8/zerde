# JSON Benchmark

This file is a running log of JSON benchmark results for `zerde` against Zig's `std.json`.

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-json -Doptimize=ReleaseFast`

## Workload

Current harness, starting at `8a3a0a9`, uses a mixed nested payload with:

- top-level scalars, enums, optionals, and fixed arrays
- a nested `metadata` struct with a renamed `publicURL` field
- an `endpoints` array of structs with bools, enums, optionals, and fixed float arrays
- a `metrics` array of structs with signed and unsigned integers, floats, optionals, and fixed string arrays
- an `events` array of structs with enums, bools, signed and unsigned integers, floats, optionals, and fixed arrays

Current scenarios:

- `small`: `4` endpoints, `6` metrics, `8` events, `1_000_000` parse iterations, `1_000_000` write iterations, `1_000_000` roundtrip iterations
- `medium`: `24` endpoints, `96` metrics, `4,500` events, `1_000` parse iterations, `1_000` write iterations, `1_000` roundtrip iterations
- `large`: `64` endpoints, `512` metrics, `450,000` events, `100` parse iterations, `100` write iterations, `100` roundtrip iterations

The current large case produces a JSON document of about `107.58 MiB`.

Runs before `8a3a0a9` used the older simpler payload, so they are not directly comparable to the newer mixed-payload runs.

## 2026-12-28 - b097446

Changes since previous run: the writer puts integers, floats and constant texts straight into the buffer of the program's writer, and takes the digits of a float without a text that it reads back (`3e19fda`). A write takes 16% to 19% less, and the canonical write 18% to 20% less. The control's write takes 3% to 7% less, although its code did not change. The canonical check takes 8% to 11% less, because it spells each float to compare it, by the same function. Parses are level.

Base is `75ae4ff`; tip is `b097446`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench json`, base and tip in turn, at a load average between 1 and 4. For this entry the harness in `bench/common.zig` was changed to take the minimum in place of the mean, the iterations were cut to 20,000, 60 and 4, and the large case has 100,000 events in place of 450,000. Compare the figures only with each other. The `std.json` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 3,900 | 3,790 | 0.97 |
| small | parse zerde diag | 3,810 | 3,730 | 0.98 |
| small | parse std.json | 7,130 | 7,080 | 0.99 |
| small | value parse zerde | 8,630 | 8,450 | 0.98 |
| small | value parse std.json | 13,830 | 13,880 | 1.00 |
| small | write zerde | 2,360 | 1,910 | 0.81 |
| small | write zerde canonical | 2,460 | 1,960 | 0.80 |
| small | verify zerde canonical | 3,960 | 3,510 | 0.89 |
| small | write std.json | 3,800 | 3,680 | 0.97 |
| small | roundtrip zerde | 6,500 | 5,890 | 0.91 |
| small | roundtrip std.json | 11,720 | 11,481 | 0.98 |
| medium | parse zerde | 1,178,754 | 1,163,854 | 0.99 |
| medium | parse zerde diag | 1,142,853 | 1,143,994 | 1.00 |
| medium | parse std.json | 2,187,975 | 2,166,746 | 0.99 |
| medium | value parse zerde | 2,648,155 | 2,633,265 | 0.99 |
| medium | value parse std.json | 4,447,053 | 4,440,952 | 1.00 |
| medium | write zerde | 658,084 | 540,782 | 0.82 |
| medium | write zerde canonical | 644,623 | 530,011 | 0.82 |
| medium | verify zerde canonical | 1,043,622 | 951,690 | 0.91 |
| medium | write std.json | 1,106,673 | 1,044,171 | 0.94 |
| medium | roundtrip zerde | 1,855,459 | 1,722,465 | 0.93 |
| medium | roundtrip std.json | 3,394,970 | 3,284,848 | 0.97 |
| large | parse zerde | 26,642,175 | 26,132,215 | 0.98 |
| large | parse zerde diag | 25,562,693 | 25,707,975 | 1.01 |
| large | parse std.json | 49,007,631 | 48,493,991 | 0.99 |
| large | value parse zerde | 60,144,153 | 58,616,901 | 0.97 |
| large | value parse std.json | 102,211,109 | 101,695,267 | 0.99 |
| large | write zerde | 14,665,325 | 12,277,495 | 0.84 |
| large | write zerde canonical | 14,495,222 | 11,832,657 | 0.82 |
| large | verify zerde canonical | 23,326,876 | 21,385,806 | 0.92 |
| large | write std.json | 24,950,370 | 23,189,674 | 0.93 |
| large | roundtrip zerde | 41,736,419 | 38,927,211 | 0.93 |
| large | roundtrip std.json | 75,405,092 | 73,119,104 | 0.97 |

## 2026-12-22 - 3e20163

Changes since previous run: typed reads own their defaults and release a value when the end check fails, a plain write counts the containers around a `Raw`, and options are checked at compile time. No row moved by more than the `std.json` rows did.

Base is `faf2ac7`; tip is `3e20163`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench json`, base and tip in turn, at a load average of about 1. The harness prints the mean, so for this entry `benchStatsFromResult` in `bench/common.zig` was changed to take the minimum, and the iterations were cut to 20,000, 60 and 4. Compare the figures only with each other. The `std.json` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 3,890 | 3,870 | 0.99 |
| small | parse zerde diag | 3,800 | 3,810 | 1.00 |
| small | parse std.json | 7,420 | 7,121 | 0.96 |
| small | value parse zerde | 8,600 | 8,600 | 1.00 |
| small | value parse std.json | 14,250 | 13,790 | 0.97 |
| small | write zerde | 2,460 | 2,350 | 0.96 |
| small | write zerde canonical | 2,600 | 2,470 | 0.95 |
| small | verify zerde canonical | 3,980 | 4,020 | 1.01 |
| small | write std.json | 3,640 | 3,820 | 1.05 |
| small | roundtrip zerde | 6,600 | 6,500 | 0.98 |
| small | roundtrip std.json | 11,950 | 11,870 | 0.99 |
| medium | parse zerde | 1,194,950 | 1,170,398 | 0.98 |
| medium | parse zerde diag | 1,156,248 | 1,141,758 | 0.99 |
| medium | parse std.json | 2,252,394 | 2,152,202 | 0.96 |
| medium | value parse zerde | 2,637,154 | 2,639,654 | 1.00 |
| medium | value parse std.json | 4,571,312 | 4,407,997 | 0.96 |
| medium | write zerde | 669,806 | 655,855 | 0.98 |
| medium | write zerde canonical | 662,577 | 649,006 | 0.98 |
| medium | verify zerde canonical | 1,044,895 | 1,036,446 | 0.99 |
| medium | write std.json | 1,049,745 | 1,088,957 | 1.04 |
| medium | roundtrip zerde | 1,885,566 | 1,834,605 | 0.97 |
| medium | roundtrip std.json | 3,387,123 | 3,359,632 | 0.99 |
| large | parse zerde | 122,836,570 | 120,348,001 | 0.98 |
| large | parse zerde diag | 119,328,424 | 117,760,763 | 0.99 |
| large | parse std.json | 230,353,856 | 217,758,076 | 0.95 |
| large | value parse zerde | 271,120,229 | 270,051,892 | 1.00 |
| large | value parse std.json | 467,314,242 | 452,448,343 | 0.97 |
| large | write zerde | 68,239,737 | 66,138,988 | 0.97 |
| large | write zerde canonical | 66,411,632 | 65,209,065 | 0.98 |
| large | verify zerde canonical | 104,104,132 | 103,365,424 | 0.99 |
| large | write std.json | 105,201,212 | 115,771,616 | 1.10 |
| large | roundtrip zerde | 190,822,803 | 185,988,215 | 0.97 |
| large | roundtrip std.json | 342,024,941 | 340,435,047 | 1.00 |

## 2026-12-18 - 922b586

Changes since previous run: the JSON writer has a canonical mode (RFC 8785, `WriteConfig.canonical`), and `json.verifyCanonical` checks canonical text without an allocator. Two rows are new: `write zerde canonical` (a typed write with `.canonical = true`, which streams, with no allocator) and `verify zerde canonical` (`verifyCanonical` over that write's output). Both use the existing payload; the payload's own integers and floats pass the exactness rule, and a check before timing verifies the written text and reads it back into the value. The plain write and parse paths are unchanged by construction (the serializer's mode is a comptime parameter, so a plain write has no new branch).

Base is `fb30095`; tip is `922b586`, which adds the rows (its parent `4c33423` holds the writer). Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Command: `taskset -c 15 zerde-bench json` on a `zig build install -Doptimize=ReleaseFast` binary, one run of each, base then tip, load average 2.3 on 24 cores with core 15 idle before each run. One run each, so read a difference of a few percent as noise; the plain rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | MiB/s (tip) |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,133 | 4,183 | 887 |
| small | write zerde | 2,684 | 2,714 | 1,366 |
| small | write zerde canonical | n/a | 2,810 | 1,456 |
| small | verify zerde canonical | n/a | 4,317 | 948 |
| medium | parse zerde | 1,215,138 | 1,252,423 | 868 |
| medium | write zerde | 703,162 | 710,539 | 1,529 |
| medium | write zerde canonical | n/a | 691,843 | 1,657 |
| medium | verify zerde canonical | n/a | 1,044,144 | 1,098 |
| large | parse zerde | 123,408,805 | 125,225,211 | 859 |
| large | write zerde | 69,337,624 | 69,818,670 | 1,541 |
| large | write zerde canonical | n/a | 68,328,306 | 1,658 |
| large | verify zerde canonical | n/a | 101,853,937 | 1,112 |

Notes:

- The canonical text of the payload is `118,794,235` bytes in the large case, the size `std.json` writes (the plain zerde text is `112,803,589`): the `f32` fields are written as their shortest `f64` text (`0.10000000149011612`), which is what makes a canonical read into an `f32` exact. The MiB/s of the canonical rows count their own output.
- A canonical write costs what the plain write costs per iteration (0.97 to 1.04 of it in the three scenarios): the fields are sorted at compile time and the integers of this payload are below 2^53, so the number rule is one compare and the existing print.
- `verifyCanonical` reads about 1.1 GiB/s, about 1.3 times the speed of a typed parse (`parse zerde`), and keeps no allocation. It reads each byte once, and compares each key with the one before it.

## 2026-11-26 - f785b34

Changes since previous run: diagnostics carry a detail (expected and found kind, bounds, range, field names), and in a diagnostic parse the field path is recorded as an error unwinds instead of pushed and popped around every field and element. The `parse zerde diag` row (`parseSliceWithDiagnostics`, borrowed strings) first appears in this log here; the base `2d9901b` already times it, so both sides have the row.

Base is `2d9901b` (the commit that adds the `parse zerde diag` row); tip is `f785b34`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `zig build bench-json -Doptimize=ReleaseFast`, three rounds, each running base then tip, load 1.5 to 3.6. The `std.json` rows are the control. The last column is tip over base, run by run.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,570 / 4,603 / 4,247 | 4,748 / 4,734 / 4,596 | 1.03 to 1.08 |
| small | parse zerde diag | 4,578 / 4,661 / 4,184 | 4,715 / 4,409 / 4,629 | 0.95 to 1.11 |
| small | parse std.json | 8,489 / 8,653 / 8,028 | 9,271 / 8,763 / 8,470 | 1.01 to 1.09 |
| medium | parse zerde | 1,381,450 / 1,355,524 / 1,298,032 | 1,427,362 / 1,367,278 / 1,347,096 | 1.01 to 1.04 |
| medium | parse zerde diag | 1,345,114 / 1,365,333 / 1,326,511 | 1,398,572 / 1,287,713 / 1,296,579 | 0.94 to 1.04 |
| medium | parse std.json | 2,440,861 / 2,445,364 / 2,546,778 | 2,457,838 / 2,444,645 / 2,469,156 | 0.97 to 1.01 |
| large | parse zerde | 138,023,964 / 142,966,855 / 136,347,437 | 144,363,939 / 148,552,043 / 136,083,509 | 1.00 to 1.05 |
| large | parse zerde diag | 134,421,115 / 153,392,086 / 133,107,967 | 141,666,730 / 148,700,908 / 133,352,386 | 0.97 to 1.05 |
| large | parse std.json | 253,774,402 / 259,807,048 / 257,670,056 | 247,607,730 / 256,546,224 / 245,190,108 | 0.95 to 0.99 |

Notes:

- Rule: the tip's median is at most the base's median plus the base's spread (max minus min of its three runs). Every `parse zerde` and `parse zerde diag` row passes.
- `parse zerde` (no diagnostics) is 1.00 to 1.08 of the base in all nine runs, medians 1.01 to 1.05; the `std.json` control moves 0.95 to 1.09 in the same runs, so a cost of a few percent on the untracked JSON path is not ruled out at this resolution.
- `parse zerde diag` is 0.94 to 1.11 of the base: recording the path on unwind costs about what the push and pop did.

## 2026-11-25 - 4542079

Changes since previous run: on targets with 64-byte vectors, the string scan takes two 32-byte steps before it switches to 64-byte steps. Most strings in this payload end within the first step.

Base is `aaaf864`; tip is `4542079`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `taskset -c 3 zig build bench-json -Doptimize=ReleaseFast`, alternating base and tip, load 2 to 5. The last column is tip over base, run by run.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,131 / 4,857 / 4,397 | 4,298 / 4,086 / 4,072 | 0.84 to 1.04 |
| small | parse std.json | 7,714 / 7,711 / 9,602 | 10,208 / 8,510 / 7,878 | 0.82 to 1.32 |
| small | write zerde | 2,827 / 2,937 / 4,429 | 3,564 / 2,762 / 2,799 | 0.63 to 1.26 |
| small | write std.json | 3,869 / 3,878 / 4,588 | 4,132 / 3,994 / 3,929 | 0.86 to 1.07 |
| small | roundtrip zerde | 7,197 / 7,296 / 7,949 | 7,072 / 7,149 / 7,464 | 0.94 to 0.98 |
| small | roundtrip std.json | 12,433 / 12,505 / 13,788 | 12,770 / 12,873 / 14,716 | 1.03 to 1.07 |
| medium | parse zerde | 1,226,882 / 1,240,699 / 1,267,633 | 1,176,803 / 1,182,125 / 1,751,011 | 0.95 to 1.38 |
| medium | parse std.json | 2,205,693 / 2,256,375 / 2,362,933 | 2,318,201 / 2,307,406 / 2,749,254 | 1.02 to 1.16 |
| medium | write zerde | 739,702 / 793,026 / 795,686 | 712,162 / 808,319 / 724,662 | 0.91 to 1.02 |
| medium | write std.json | 1,096,687 / 1,403,234 / 1,133,654 | 1,128,081 / 1,113,103 / 1,105,461 | 0.79 to 1.03 |
| medium | roundtrip zerde | 2,022,916 / 2,575,626 / 2,091,921 | 2,070,370 / 1,956,187 / 1,973,189 | 0.76 to 1.02 |
| medium | roundtrip std.json | 3,657,485 / 3,950,751 / 3,647,162 | 3,485,281 / 3,469,004 / 3,526,386 | 0.88 to 0.97 |
| large | parse zerde | 134,093,493 / 127,182,466 / 137,054,864 | 123,936,279 / 123,010,142 / 122,430,552 | 0.89 to 0.97 |
| large | parse std.json | 222,832,909 / 237,277,741 / 239,334,106 | 226,967,278 / 261,666,914 / 228,895,564 | 0.96 to 1.10 |
| large | write zerde | 70,303,620 / 74,456,509 / 71,182,942 | 70,582,820 / 71,673,240 / 70,233,840 | 0.96 to 1.00 |
| large | write std.json | 106,510,566 / 109,547,712 / 108,013,273 | 106,194,679 / 115,934,174 / 106,628,144 | 0.99 to 1.06 |
| large | roundtrip zerde | 194,737,773 / 202,670,674 / 196,544,571 | 193,291,318 / 192,502,212 / 190,915,915 | 0.95 to 0.99 |
| large | roundtrip std.json | 334,810,639 / 354,953,780 / 345,852,628 | 347,181,204 / 344,326,398 / 333,558,383 | 0.96 to 1.04 |

Notes:

- Large parse is 0.89 to 0.97 of the base. The third medium tip run is slow for `std.json` too (2,749,254 ns), so that run was probably disturbed; the other two medium tip runs are 0.95 to 0.96 of the base.
- An ad hoc probe (not in the repository), pinned to one core, took the best of 12 large or 400 medium parses with a retained arena. Large parse: 108.6 to 110.4 ms in five of six rounds (one round 116.8 ms), against 116.1 to 119.0 ms at `aaaf864` and 114.1 to 115.0 ms at `03beb0e`. Medium parse: 1,039,610 to 1,057,201 ns, against 1,113,962 to 1,119,153 ns and 1,093,722 to 1,107,831 ns.

## 2026-11-25 - e07eb8c

Changes since previous run: default-path fixes. The string scan reads its first match as a bit mask; `std.simd.firstTrue` took a horizontal minimum over 64 lanes. The scan also notes whether a run holds a byte of 0x80 or above, so an ASCII run skips the UTF-8 check. The writer emits field names and enum names as bytes built at compile time.

Base is `03beb0e`, as in the `52757c8` entry; tip is `e07eb8c`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `zig build bench-json -Doptimize=ReleaseFast` under one `flock`, alternating base and tip. The table shows a set of three pairs at load 2 to 5. An earlier set at load 2 to 12 is noisier (the `std.json` control moved 0.99 to 1.25); its parse rows follow the table.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,362 / 4,477 / 4,296 | 4,145 / 4,274 / 4,285 | 0.95 to 1.00 |
| small | parse std.json | 7,843 / 7,936 / 7,828 | 7,814 / 8,534 / 7,754 | 0.99 to 1.08 |
| small | write zerde | 3,405 / 3,412 / 3,447 | 2,947 / 2,928 / 2,869 | 0.83 to 0.87 |
| small | write std.json | 3,949 / 3,909 / 3,912 | 3,843 / 3,875 / 3,817 | 0.97 to 0.99 |
| small | roundtrip zerde | 8,426 / 8,361 / 9,653 | 7,306 / 7,467 / 7,337 | 0.76 to 0.89 |
| small | roundtrip std.json | 13,029 / 12,738 / 13,210 | 12,666 / 14,291 / 12,462 | 0.94 to 1.12 |
| medium | parse zerde | 1,232,638 / 1,213,688 / 1,232,783 | 1,297,257 / 1,253,299 / 1,324,229 | 1.03 to 1.07 |
| medium | parse std.json | 2,336,482 / 2,231,743 / 2,826,390 | 2,450,578 / 2,340,124 / 2,238,098 | 0.79 to 1.05 |
| medium | write zerde | 958,634 / 947,272 / 1,016,852 | 774,761 / 744,034 / 732,183 | 0.72 to 0.81 |
| medium | write std.json | 1,097,580 / 1,077,382 / 1,129,367 | 1,088,111 / 1,128,965 / 1,079,413 | 0.96 to 1.05 |
| medium | roundtrip zerde | 2,214,639 / 2,204,145 / 2,245,266 | 2,261,713 / 2,048,737 / 2,002,912 | 0.89 to 1.02 |
| medium | roundtrip std.json | 3,535,611 / 3,408,501 / 3,483,469 | 3,406,240 / 3,444,362 / 3,364,090 | 0.96 to 1.01 |
| large | parse zerde | 132,295,106 / 123,867,856 / 136,191,280 | 137,931,135 / 145,028,796 / 134,249,843 | 0.99 to 1.17 |
| large | parse std.json | 227,015,694 / 223,074,371 / 224,078,599 | 226,849,074 / 240,354,209 / 224,392,942 | 1.00 to 1.08 |
| large | write zerde | 92,967,951 / 92,653,629 / 94,181,370 | 75,230,277 / 74,491,980 / 72,207,548 | 0.77 to 0.81 |
| large | write std.json | 106,118,215 / 105,974,634 / 106,773,277 | 105,371,084 / 106,428,196 / 106,857,267 | 0.99 to 1.00 |
| large | roundtrip zerde | 226,073,225 / 219,563,687 / 216,152,418 | 196,538,963 / 201,898,766 / 205,117,878 | 0.87 to 0.95 |
| large | roundtrip std.json | 362,526,159 / 355,546,739 / 333,878,049 | 335,800,990 / 333,428,909 / 332,642,493 | 0.93 to 1.00 |

Parse rows of the set at load 2 to 12:

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,200 / 4,254 / 4,344 | 4,208 / 4,668 / 4,113 | 0.95 to 1.10 |
| small | parse std.json | 7,921 / 8,021 / 7,838 | 8,046 / 9,479 / 7,725 | 0.99 to 1.18 |
| medium | parse zerde | 1,257,437 / 1,365,033 / 1,213,585 | 1,437,319 / 1,444,077 / 1,247,557 | 1.03 to 1.14 |
| medium | parse std.json | 2,243,243 / 2,217,791 / 2,237,544 | 2,611,169 / 2,715,773 / 2,351,927 | 1.05 to 1.22 |
| large | parse zerde | 127,600,087 / 139,801,705 / 121,681,496 | 150,305,731 / 150,151,805 / 140,157,420 | 1.07 to 1.18 |
| large | parse std.json | 227,227,331 / 244,368,303 / 222,994,576 | 283,734,866 / 276,511,630 / 228,832,755 | 1.03 to 1.25 |

Notes:

- Small parse is at the base (0.95 to 1.00). Medium parse is 1.03 to 1.07 and large parse 0.99 to 1.17, while `std.json` moved 0.79 to 1.08 on the same pairs. Write is 0.72 to 0.87 and roundtrip 0.76 to 1.02.
- Steady-state parse, pinned to one core (`taskset -c 3`), best of 12 (large) or 400 (medium) parses in one process with a retained arena: large 116.4 to 117.6 ms (tip) against 113.7 to 115.1 ms (base); medium 1,114,000 to 1,124,000 ns against 1,091,000 to 1,106,000 ns. Both ratios are about 1.02.
- The remaining large-parse cost is not attributed. Gating the `max_items` count at compile time, as the CBOR reader does, did not move the medium parse (1,175,000 to 1,188,000 ns).

## 2026-11-25 - 52757c8

The whole branch against its base, on the default path (no new option set).

Base is `03beb0e` (`origin/zig-0.17`); tip is `52757c8` (`fix/library-review`). Environment: `Linux x86_64` (WSL2, 24 cores, shared), Zig `0.17.1`. Command: `zig build bench-json -Doptimize=ReleaseFast` under one `flock`, three runs each, alternating base and tip suite by suite. Load average was 2 to 10. The comparison library's rows control for machine load.

The repeated-key change (`5870942`) adds a key record to an untyped read and to each unknown member that a typed read skips. MessagePack and BSON also walk each skipped value. This payload has no unknown members and these rows read no untyped value, so none of that cost shows here. The `5870942` entry below gives the untyped cost.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 4,553 / 4,306 / 4,173 | 5,460 / 5,642 / 5,387 | 1.20 to 1.31 |
| small | parse std.json | 8,554 / 9,486 / 7,941 | 7,904 / 7,867 / 7,679 | 0.83 to 0.97 |
| small | write zerde | 3,791 / 3,866 / 3,380 | 4,107 / 3,813 / 3,693 | 0.99 to 1.09 |
| small | write std.json | 4,342 / 4,420 / 3,896 | 3,917 / 4,013 / 3,849 | 0.90 to 0.99 |
| small | roundtrip zerde | 8,952 / 8,113 / 7,912 | 9,568 / 9,689 / 9,305 | 1.07 to 1.19 |
| small | roundtrip std.json | 13,759 / 12,932 / 12,586 | 12,608 / 12,894 / 12,390 | 0.92 to 1.00 |
| medium | parse zerde | 1,317,897 / 1,219,791 / 1,232,755 | 1,693,376 / 1,665,682 / 1,628,898 | 1.28 to 1.37 |
| medium | parse std.json | 2,435,126 / 2,392,516 / 2,288,067 | 2,277,747 / 2,305,354 / 2,229,883 | 0.94 to 0.97 |
| medium | write zerde | 1,063,792 / 947,730 / 931,892 | 1,037,989 / 1,045,238 / 1,024,263 | 0.98 to 1.10 |
| medium | write std.json | 1,193,365 / 1,094,399 / 1,082,511 | 1,114,360 / 1,125,439 / 1,077,175 | 0.93 to 1.03 |
| medium | roundtrip zerde | 2,362,280 / 2,212,770 / 2,187,343 | 2,707,661 / 2,760,847 / 2,661,195 | 1.15 to 1.25 |
| medium | roundtrip std.json | 3,936,448 / 3,566,339 / 3,368,251 | 3,527,318 / 4,884,455 / 3,398,454 | 0.90 to 1.37 |
| large | parse zerde | 139,041,044 / 127,926,873 / 124,800,033 | 173,697,068 / 174,334,566 / 165,430,531 | 1.25 to 1.36 |
| large | parse std.json | 236,067,404 / 230,138,257 / 228,781,311 | 240,039,975 / 233,706,440 / 223,133,861 | 0.98 to 1.02 |
| large | write zerde | 97,250,963 / 96,876,569 / 91,413,290 | 111,421,542 / 102,416,601 / 100,896,647 | 1.06 to 1.15 |
| large | write std.json | 108,038,928 / 108,972,292 / 105,366,798 | 127,636,997 / 110,204,889 / 106,166,260 | 1.01 to 1.18 |
| large | roundtrip zerde | 225,912,855 / 219,647,458 / 215,110,652 | 302,445,863 / 268,702,885 / 264,633,642 | 1.22 to 1.34 |
| large | roundtrip std.json | 345,835,036 / 342,191,323 / 330,302,559 | 392,901,862 / 344,054,666 / 335,757,349 | 1.01 to 1.14 |

Notes:

- The typed zerde parse is 1.20 to 1.37 times the base in every pair and scenario. The roundtrip is 1.07 to 1.34 and the write 0.98 to 1.15. The `std.json` control moved 0.83 to 1.18, except one medium roundtrip run (1.37). The parse cost comes from the branch, not from the repeated-key check: the `5870942` entry measured the typed parse unchanged across that commit. These runs do not show which read change (UTF-8 checks on every string, limits, the destination-passing walk) causes it.

## 2026-11-24 - 5870942

Changes since previous run:

- every read refuses an object that names a key twice: the JSON deserializer records each key it returns (and each unknown key a typed read skips, unless the type denies unknown members) and checks the keys when the object closes
- new rows `value parse zerde` and `value parse std.json`: the same input into `zerde.value` and into `std.json.Value` (both refuse a repeated name)

Environment: `Linux x86_64` (WSL2, 24 cores, shared; load average 3 to 10), Zig `0.17.1`. "Before" is `1ed10b9`, which added the value rows; "after" is `5870942`. Command: `zig build bench-json -Doptimize=ReleaseFast` under one `flock`, three runs each, alternating before and after. Cells give ns/op for run 1 / run 2 / run 3.

| Row | Scenario | Before | After |
| --- | --- | ---: | ---: |
| value parse zerde | small | 7939 / 8265 / 7913 | 10334 / 10056 / 10221 |
| value parse zerde | medium | 2411320 / 2408970 / 2441306 | 3295482 / 3075614 / 3475500 |
| value parse zerde | large | 252130956 / 249342836 / 255650040 | 330518157 / 319929492 / 334972429 |
| value parse std.json | small | 15644 / 15513 / 15336 | 16260 / 15013 / 15626 |
| value parse std.json | large | 528656169 / 479105537 / 485833036 | 518953828 / 479640622 / 483995081 |
| parse zerde (typed) | small | 5513 / 5485 / 6456 | 5776 / 5418 / 5748 |
| parse zerde (typed) | large | 165406066 / 163523097 / 165058272 | 169912025 / 166403705 / 168057518 |

Notes:

- the untyped read costs 25 to 35% more for the repeated-key check (a key record and a sort per object); it stays about 1.5x faster than `std.json.Value`, which makes the same check
- the typed parse is unchanged within the spread: a typed read records only unknown keys, and the payload has none

## 2026-11-23 - 4881395

Changes since previous run:

- strings are checked for UTF-8 on every path, integer fields refuse `1.0` and `1e2`, float fields refuse an overflowing number, skipped numbers are not converted, and the writer checks that a float is finite

Environment for this entry: `Linux x86_64`, Zig `0.17.1`. "Before" is `6e4bf79`, built and run on the same machine in the same session; compare only the two columns of this entry. Command: `zig build bench-json -Doptimize=ReleaseFast`, one run each.

| Operation | Scenario | Before zerde ns/op | After zerde ns/op | Change |
| --- | --- | ---: | ---: | ---: |
| parse | small | 12493.67 | 13486.23 | +7.9% |
| parse | medium | 3833978.95 | 3663706.54 | -4.4% |
| parse | large | 403884062.45 | 385666066.25 | -4.5% |
| write | small | 9476.61 | 8526.60 | -10.0% |
| write | medium | 2621730.71 | 2860680.71 | +9.1% |
| write | large | 251300831.55 | 238833656.78 | -5.0% |
| roundtrip | small | 23812.16 | 21550.11 | -9.5% |
| roundtrip | medium | 6113220.87 | 6559989.84 | +7.3% |
| roundtrip | large | 636839147.98 | 611484324.65 | -4.0% |

Notes:

- the write path moved by up to 10% in both directions on code that changed by one comparison, so changes under about 10% are within this machine's run-to-run noise
- no parse or write regression stands out; a repeat run on the benchmark machine would settle the small parse case

## 2026-04-21 - a7c1073

Changes since previous run:

- added JSON-native `readInt(T)` and `readFloat(T)` so the typed layer no longer forces integer and float fields through the generic `Number` token path
- factored number scanning into a reusable parser helper so the JSON backend can parse once and then decode directly into the requested numeric type
- kept the simpler object-field path; earlier JSON-specific field-index experiments were slower and were not kept

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 1000000 | 6040.24 | 614.02 | 13229.65 | 280.34 | `zerde` 2.19x faster |
| medium | 1,139,497 B | 1000 | 1840889.39 | 590.32 | 3873659.17 | 280.54 | `zerde` 2.10x faster |
| large | 112,803,589 B | 100 | 183837443.31 | 585.18 | 384019271.25 | 280.14 | `zerde` 2.09x faster |

### Write

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 5530.54 | 670.61 | 6528.60 | 626.52 | `zerde` 1.18x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 1454993.16 | 746.88 | 1782102.04 | 643.35 | `zerde` 1.22x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 142903280.83 | 752.80 | 176081635.85 | 643.40 | `zerde` 1.23x faster |

### Roundtrip

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 11715.38 | 633.16 | 20137.24 | 406.24 | `zerde` 1.72x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 3316687.39 | 655.30 | 5781347.66 | 396.63 | `zerde` 1.74x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 325798481.31 | 660.40 | 563453299.13 | 402.13 | `zerde` 1.73x faster |

### Notes

- This was a JSON read-path optimization, so the important result is parse moving back above `2x` on all three scenarios.
- No JSON write-path logic changed in this commit; any write movement in this rerun should be treated as incidental rather than as a new serializer claim.

## 2026-04-21 - ced89d0

Changes since previous run:

- reran the JSON benchmark on current `HEAD` after the parse-path intermediate string copy removal work landed in other backends
- no JSON-specific serializer or deserializer logic changed in this commit
- this entry refreshes the JSON baseline for the current tree

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 1000000 | 6960.21 | 532.95 | 13179.55 | 281.51 | `zerde` 1.89x faster |
| medium | 1,139,497 B | 1000 | 2214637.38 | 490.75 | 3883109.63 | 279.74 | `zerde` 1.75x faster |
| large | 112,803,589 B | 100 | 221890132.90 | 484.83 | 382975143.81 | 280.90 | `zerde` 1.73x faster |

### Write

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 4989.50 | 743.39 | 5749.57 | 711.62 | `zerde` 1.15x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 1417287.86 | 766.84 | 1657872.43 | 691.24 | `zerde` 1.17x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 140076900.40 | 767.99 | 163364282.92 | 693.49 | `zerde` 1.17x faster |

### Roundtrip

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 11988.20 | 618.14 | 19358.46 | 422.31 | `zerde` 1.61x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 3671194.40 | 592.06 | 5643909.37 | 406.16 | `zerde` 1.54x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 359774314.60 | 598.03 | 549229499.99 | 412.55 | `zerde` 1.53x faster |

### Notes

- `std.json` still produces a larger document on this workload, so write and roundtrip throughput use per-library byte counts.
- This run is slower than the previous JSON-only snapshot, but `zerde` still stays clearly ahead on parse, write, and roundtrip in all three scenarios.

## 2026-04-20 - b9b03f2

Changes since previous run:

- added end-to-end JSON roundtrip benchmarks
- roundtrip now validates `typed -> bytes -> typed` correctness once per scenario before entering the timed loop
- the harness records separate `std.json` write sizes because `std.json` emits a larger document than `zerde` on the shared mixed payload

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 1000000 | 5610.85 | 661.01 | 12880.34 | 287.95 | `zerde` 2.30x faster |
| medium | 1,139,497 B | 1000 | 1742032.13 | 623.82 | 3815532.38 | 284.81 | `zerde` 2.19x faster |
| large | 112,803,589 B | 100 | 173975188.75 | 618.35 | 376462378.75 | 285.76 | `zerde` 2.16x faster |

### Write

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 4784.75 | 775.14 | 5506.06 | 742.87 | `zerde` 1.15x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 1292649.25 | 840.68 | 1533028.00 | 747.88 | `zerde` 1.19x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 127489172.09 | 843.82 | 149742352.09 | 756.57 | `zerde` 1.17x faster |

### Roundtrip

| Scenario | zerde Size | std.json Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,889 B | 4,289 B | 1000000 | 10421.09 | 711.80 | 18902.82 | 432.77 | `zerde` 1.81x faster |
| medium | 1,139,497 B | 1,202,217 B | 1000 | 3054196.46 | 711.62 | 5414850.13 | 423.47 | `zerde` 1.77x faster |
| large | 112,803,589 B | 118,794,235 B | 100 | 299403212.50 | 718.62 | 531540714.17 | 426.27 | `zerde` 1.78x faster |

### Notes

- `std.json` still parses the same canonical `zerde` input in the parse benchmark, but its own serializer produces a larger output on this workload, so write and roundtrip throughput now use per-library byte counts.
- Roundtrip correctness is checked once before timing for each scenario so the measured numbers stay focused on serialization and deserialization work.

## 2026-04-20 - 8ae56d3

Changes since previous run:

- removed the old runtime `Value` fallback path, so the package now relies on typed format backends only
- renamed the aliased JSON slice parse API to `parseSliceAliased`
- added README and source-level documentation across the package

### Parse

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 5498.19 | 674.73 | 12760.10 | 290.73 | `zerde` 2.32x faster |
| medium | 1,139,498 B | 1000 | 1693899.29 | 641.54 | 3816176.96 | 284.76 | `zerde` 2.25x faster |
| large | 112,803,590 B | 100 | 168851010.00 | 637.12 | 377039325.00 | 285.32 | `zerde` 2.23x faster |

### Write

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 4676.09 | 793.35 | 5518.36 | 672.26 | `zerde` 1.18x faster |
| medium | 1,139,498 B | 1000 | 1266087.50 | 858.32 | 1528167.92 | 711.12 | `zerde` 1.21x faster |
| large | 112,803,590 B | 100 | 125885706.25 | 854.57 | 150331443.33 | 715.60 | `zerde` 1.19x faster |

### Notes

- Performance stayed within noise of the previous aliased-slice run, which is what we want from a cleanup and documentation pass.
- This run was taken on a clean commit after removing the runtime tree fallback, not on a dirty working tree.

## 2026-04-20 - 1804f43

Changes since previous run:

- added an explicit slice-parse path that can alias unescaped JSON strings directly from the input buffer when the caller keeps the input alive
- switched the benchmark to compare `zerde`'s aliased parse path against `std.json.parseFromSliceLeaky`, so both parsers are allowed to reuse the input slice

### Parse

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 5457.33 | 679.78 | 12809.68 | 289.61 | `zerde` 2.35x faster |
| medium | 1,139,498 B | 1000 | 1686185.67 | 644.48 | 3800610.25 | 285.93 | `zerde` 2.25x faster |
| large | 112,803,590 B | 100 | 168133617.50 | 639.84 | 376343222.09 | 285.85 | `zerde` 2.24x faster |

### Write

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 4671.43 | 794.14 | 5510.73 | 673.19 | `zerde` 1.18x faster |
| medium | 1,139,498 B | 1000 | 1262402.46 | 860.83 | 1521429.42 | 714.27 | `zerde` 1.21x faster |
| large | 112,803,590 B | 100 | 125214744.17 | 859.15 | 150374654.17 | 715.40 | `zerde` 1.20x faster |

### Notes

- Parse improved by about `4.2%` on small, `3.1%` on medium, and `3.3%` on large compared with the previous mixed-payload run.
- Write stayed in the same range as the previous run because this change only affects the typed JSON read path.

## 2026-04-20 - 8a3a0a9

Changes since previous run:

- replaced the benchmark payload with a more realistic nested document that exercises strings, bools, signed and unsigned integers, floats, optionals, enums, fixed arrays, slices, and nested structs
- switched benchmark iteration counts to fixed values: `1_000_000` for small, `1_000` for medium, and `100` for large

### Parse

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 5687.70 | 652.25 | 12836.01 | 289.01 | `zerde` 2.26x faster |
| medium | 1,139,498 B | 1000 | 1737680.04 | 625.38 | 3804823.33 | 285.61 | `zerde` 2.19x faster |
| large | 112,803,590 B | 100 | 173746168.75 | 619.17 | 380069327.50 | 283.05 | `zerde` 2.19x faster |

### Write

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 3,890 B | 1000000 | 4649.56 | 797.88 | 5479.65 | 677.01 | `zerde` 1.18x faster |
| medium | 1,139,498 B | 1000 | 1264018.00 | 859.73 | 1514801.38 | 717.39 | `zerde` 1.20x faster |
| large | 112,803,590 B | 100 | 124516359.16 | 863.97 | 149503560.42 | 719.57 | `zerde` 1.20x faster |

### Notes

- This is the first run using the richer mixed payload, so compare it against future entries with the same workload rather than the older simpler runs below.
- The large workload is now truly mixed data rather than a tiny wrapper around one dominant numeric array.

## 2026-04-20 - 5187fab

Changes since previous run:

- kept original integer and float types through the serializer instead of widening everything to `i128` and `f64`
- switched JSON string escaping to `std.json.Stringify.encodeJsonString`, which writes contiguous runs instead of emitting normal bytes one at a time

### Parse

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 594 B | 100000 | 1061.25 | 533.79 | 2344.17 | 241.66 | `zerde` 2.21x faster |
| medium | 1,193,982 B | 56 | 3026555.80 | 376.23 | 6045828.86 | 188.34 | `zerde` 2.00x faster |
| large | 108,926,312 B | 1 | 302906792.00 | 342.94 | 575346375.00 | 180.55 | `zerde` 1.90x faster |

### Write

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 594 B | 100000 | 543.63 | 1042.05 | 672.06 | 842.90 | `zerde` 1.24x faster |
| medium | 1,193,982 B | 56 | 1058150.29 | 1076.09 | 1213110.13 | 938.64 | `zerde` 1.15x faster |
| large | 108,926,312 B | 1 | 139605667.00 | 744.10 | 154164167.00 | 673.83 | `zerde` 1.10x faster |

### Notes

- Parse stayed in the same range as the previous run.
- Write throughput flipped from slower-than-`std.json` to faster-than-`std.json` in all three scenarios.

## 2026-04-20 - 0407065

Changes since previous run:

- initial scenario-based benchmark harness with `small`, `medium`, and `large` payloads

### Parse

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 594 B | 100000 | 1117.14 | 507.08 | 2338.16 | 242.28 | `zerde` 2.09x faster |
| medium | 1,193,982 B | 56 | 3038775.30 | 374.71 | 5983440.48 | 190.30 | `zerde` 1.97x faster |
| large | 108,926,312 B | 1 | 300554833.00 | 345.63 | 575630916.00 | 180.46 | `zerde` 1.91x faster |

### Write

| Scenario | JSON Size | Iterations | zerde ns/op | zerde MiB/s | std.json ns/op | std.json MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 594 B | 100000 | 752.66 | 752.64 | 667.38 | 848.81 | `zerde` 12.8% slower |
| medium | 1,193,982 B | 56 | 1365147.32 | 834.10 | 1203385.41 | 946.22 | `zerde` 13.4% slower |
| large | 108,926,312 B | 1 | 169926625.00 | 611.32 | 161201958.00 | 644.41 | `zerde` 5.4% slower |
