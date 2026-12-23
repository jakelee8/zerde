# CBOR Benchmark

This file is a running log of CBOR benchmark results for `zerde` against `zbor`.

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-cbor -Doptimize=ReleaseFast`

## Workload

Current harness uses the same mixed nested payload family as the JSON benchmark, encoded as CBOR:

- top-level scalars, enums, optionals, and fixed arrays
- a nested `metadata` struct with a renamed `publicURL` field
- an `endpoints` array of structs with bools, enums, optionals, and fixed float arrays
- a `metrics` array of structs with signed and unsigned integers, floats, optionals, and fixed string arrays
- an `events` array of structs with enums, bools, signed and unsigned integers, floats, optionals, and fixed arrays
- parse measured against one canonical CBOR document per scenario

Current scenarios:

- `small`: `4` endpoints, `6` metrics, `8` events, `1_000_000` parse iterations, `1_000_000` write iterations, `1_000_000` roundtrip iterations
- `medium`: `24` endpoints, `96` metrics, `4,500` events, `1_000` parse iterations, `1_000` write iterations, `1_000` roundtrip iterations
- `large`: `64` endpoints, `512` metrics, `450,000` events, `100` parse iterations, `100` write iterations, `100` roundtrip iterations

The current large case produces a canonical CBOR document of about `76.22 MiB`, with write outputs of about `76.22 MiB` for `zerde` and `75.28 MiB` for `zbor`.

## 2026-12-22 - 3e20163

Changes since previous run: a list grows with the input instead of being allocated from its head, a typed write counts the open containers, and the UTF-8 check of text up to 32 bytes reads words instead of bytes (`bulk.validUtf8`). Reads are about 7% faster; a build without the last change was as fast as the base.

Base is `faf2ac7`; tip is `3e20163`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, shared), Zig `0.17.1`. Each figure is the fastest single iteration of three runs of `taskset -c 21 zerde-bench cbor`, base and tip in turn, at a load average of about 1. The harness prints the mean, so for this entry `benchStatsFromResult` in `bench/common.zig` was changed to take the minimum, and the iterations were cut to 20,000, 60 and 4. Compare the figures only with each other. The `zbor` rows are the control.

| Scenario | Row | Base ns/op | Tip ns/op | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 2,460 | 2,260 | 0.92 |
| small | parse zerde diag | 2,540 | 2,430 | 0.96 |
| small | parse zbor | 12,940 | 12,890 | 1.00 |
| small | write zerde | 930 | 880 | 0.95 |
| small | write zbor | 1,750 | 1,880 | 1.07 |
| small | roundtrip zerde | 3,510 | 3,290 | 0.94 |
| small | roundtrip zbor | 15,910 | 15,720 | 0.99 |
| medium | parse zerde | 743,218 | 686,857 | 0.92 |
| medium | parse zerde diag | 788,789 | 734,397 | 0.93 |
| medium | parse zbor | 4,024,388 | 4,041,628 | 1.00 |
| medium | write zerde | 299,857 | 284,097 | 0.95 |
| medium | write zbor | 522,493 | 544,583 | 1.04 |
| medium | roundtrip zerde | 1,047,485 | 975,964 | 0.93 |
| medium | roundtrip zbor | 4,850,078 | 4,789,817 | 0.99 |
| large | parse zerde | 74,493,360 | 69,335,840 | 0.93 |
| large | parse zerde diag | 79,351,209 | 73,791,238 | 0.93 |
| large | parse zbor | 405,532,963 | 404,467,798 | 1.00 |
| large | write zerde | 30,422,480 | 28,877,290 | 0.95 |
| large | write zbor | 52,457,170 | 55,108,349 | 1.05 |
| large | roundtrip zerde | 105,031,452 | 98,354,613 | 0.94 |
| large | roundtrip zbor | 483,126,583 | 479,959,688 | 0.99 |

## 2026-12-13 - 6fa5979

Changes since previous run: a struct key, a skipped map's key and an unknown key are read through tag 55799 in a lenient read, a key behind a run of tags is recorded without a recursion per tag, `trusted_text` applies to stream reads, and the whole-input and resumable readers share their head checks and helpers.

Base is `a532cb2`; tip is `6fa5979`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `taskset -c 3 zig build bench-cbor -Doptimize=ReleaseFast`, three rounds in the order base, tip / tip, base / base, tip. The zbor rows are the control. The machine was busier than in the previous run: the largest spread of the three base rounds of a zerde row is 33% of its median (zbor rows: 38%), against 5% (zbor rows: 20%) in the previous entry.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) |
| --- | --- | ---: | ---: |
| small | parse zerde | 2,552 / 2,628 / 2,850 | 2,838 / 3,383 / 3,562 |
| small | parse zerde diag | 2,564 / 3,437 / 2,653 | 2,765 / 4,022 / 2,916 |
| small | parse zbor | 13,901 / 16,444 / 16,206 | 13,996 / 13,985 / 14,300 |
| medium | parse zerde | 757,968 / 761,525 / 976,796 | 785,302 / 1,024,987 / 813,179 |
| medium | parse zerde diag | 763,754 / 773,765 / 969,408 | 817,861 / 827,398 / 847,382 |
| medium | parse zbor | 4,284,886 / 4,292,192 / 5,911,400 | 4,106,268 / 5,393,925 / 4,356,648 |
| large | parse zerde | 74.15M / 76.71M / 79.16M | 79.55M / 82.74M / 81.39M |
| large | parse zerde diag | 75.01M / 77.20M / 81.43M | 86.88M / 95.18M / 83.36M |
| large | parse zbor | 413.47M / 453.08M / 470.14M | 632.50M / 518.03M / 437.30M |
| small | write zerde | 1,020 / 1,051 / 1,078 | 1,013 / 1,310 / 1,038 |
| small | write zbor | 1,867 / 1,899 / 2,413 | 2,238 / 2,240 / 2,305 |
| medium | write zerde | 323,216 / 341,142 / 403,672 | 316,097 / 330,897 / 319,474 |
| medium | write zbor | 551,929 / 572,149 / 754,422 | 587,490 / 599,143 / 606,441 |
| large | write zerde | 33.08M / 32.33M / 32.46M | 52.65M / 33.54M / 33.10M |
| large | write zbor | 54.52M / 55.13M / 57.86M | 83.13M / 67.03M / 74.51M |
| small | roundtrip zerde | 3,754 / 3,718 / 4,138 | 4,015 / 4,370 / 4,272 |
| small | roundtrip zbor | 16,722 / 22,356 / 19,912 | 17,568 / 24,348 / 17,923 |
| medium | roundtrip zerde | 1,070,317 / 1,113,264 / 1,386,678 | 1,100,893 / 1,152,871 / 1,160,847 |
| medium | roundtrip zbor | 5,032,856 / 5,250,723 / 5,473,882 | 4,922,898 / 5,112,346 / 5,193,025 |
| large | roundtrip zerde | 107.01M / 133.55M / 117.08M | 119.84M / 122.43M / 144.09M |
| large | roundtrip zbor | 491.89M / 546.15M / 568.55M | 620.21M / 532.91M / 556.26M |

Notes:

- A row counts as moved when its tip median differs from its base median by more than the spread of the three base rounds and by more than the zbor row of the same scenario and operation moved.
- `small parse zerde` moved: the tip median is 1.29 of the base (spread 11%), while `small parse zbor` is 0.86 of its base. `small roundtrip zerde` moved: 1.14 of the base (spread 11%), while `small roundtrip zbor` is 0.90.
- `large parse zerde` is 1.06 of the base and slower in each tip round than in each base round, but inside the 6.5% base spread. `large parse zerde diag` is 1.13 (spread 8%), and `large parse zbor` moved by 1.14 in the same rounds, so it does not count as moved.
- No write row moved: `write zerde` medians are 0.94 to 1.03 of the base.
- The struct key lookup (`lookupKey`) reads each key's head through `nextKeyHead`, the loop over tag 55799, in strict and lenient reads. That is on the parse path of each struct field, which fits a parse-only move. This cause is not measured, and with this much noise the size of the move is uncertain: a quieter rerun can narrow it.

## 2026-12-03 - 83369b3

Changes since previous run: the `allowed_tags`, `allowed_key_kinds` and `allowed_simple_values` read options. They change only the reader: `nextHead`, `skipItem`, `recordKeyItem`, `readNull`, `readBool`, the key reads and the resumable reader.

Base is `93da791`; tip is `83369b3`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `taskset -c 3 zig build bench-cbor -Doptimize=ReleaseFast`, three rounds with the order rotated (base, tip / tip, base / base, tip). The zbor rows are the control. The first large tip run was disturbed by the machine; its values are in brackets and left out of the notes.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) |
| --- | --- | ---: | ---: |
| small | parse zerde | 2,568 / 2,563 / 2,565 | 2,545 / 2,598 / 2,539 |
| small | parse zbor | 14,216 / 14,954 / 14,231 | 14,015 / 14,161 / 14,154 |
| medium | parse zerde | 769,260 / 747,664 / 750,454 | 766,655 / 752,468 / 739,148 |
| medium | parse zbor | 4,351,255 / 4,530,041 / 4,368,889 | 4,265,673 / 4,211,477 / 4,181,227 |
| large | parse zerde | 73.93M / 74.12M / 74.12M | [75.26M] / 74.43M / 73.20M |
| large | parse zbor | 428.01M / 430.21M / 430.33M | [612.70M] / 420.05M / 417.63M |
| small | write zerde | 1,013 / 1,061 / 1,024 | 1,073 / 1,145 / 1,117 |
| small | write zbor | 2,062 / 2,182 / 2,092 | 1,974 / 1,965 / 1,940 |
| medium | write zerde | 315,098 / 318,913 / 313,827 | 321,551 / 327,394 / 322,335 |
| medium | write zbor | 573,210 / 686,001 / 579,473 | 572,169 / 566,177 / 555,813 |
| large | write zerde | 31.09M / 31.25M / 31.52M | [42.56M] / 32.04M / 31.99M |
| large | write zbor | 56.41M / 57.47M / 57.29M | [82.25M] / 54.59M / 54.21M |

Notes:

- `parse zerde` does not move: tip medians are 0.99 to 1.00 of the base for small and medium and 1.00 for large (the two undisturbed runs), which is inside the spread of the runs.
- `write zerde` is 2% to 10% slower on tip in the full run, and 1% to 4% in a run of small and medium only, though no write code changed. The write functions in the two binaries have the same size and the same instructions; they differ only in the names of generic instances and in the addresses of the data they read (checked with `objdump`). The reader functions differ in size, so the write code and its data sit at other addresses. The `zbor` rows, whose code did not change either, move by up to 7% between the same builds, so a ratio against them does not isolate the cause. A base build with no-op padding in `skipItem` moves `write zerde` by -2% to +1%. No change of the options' code can remove a placement effect, so none was made.

## 2026-11-26 - f785b34

Changes since previous run: diagnostics carry a detail (expected and found kind, bounds, range, field names), and in a diagnostic parse the field path is recorded as an error unwinds instead of pushed and popped around every field and element. The `parse zerde diag` row (`parseSliceWithDiagnostics`, borrowed strings) first appears in this log here; the base `2d9901b` already times it, so both sides have the row.

Base is `2d9901b` (the commit that adds the `parse zerde diag` row); tip is `f785b34`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `zig build bench-cbor -Doptimize=ReleaseFast`, three rounds, each running base then tip, load 1.5 to 3.6. The zbor rows are the control. The last column is tip over base, run by run.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 2,633 / 2,708 / 2,776 | 2,778 / 2,515 / 2,677 | 0.93 to 1.06 |
| small | parse zerde diag | 3,822 / 2,987 / 2,969 | 2,856 / 2,590 / 2,761 | 0.75 to 0.93 |
| small | parse zbor | 15,435 / 15,064 / 14,903 | 15,604 / 13,853 / 14,654 | 0.92 to 1.01 |
| medium | parse zerde | 790,159 / 812,016 / 788,214 | 835,655 / 735,490 / 782,702 | 0.91 to 1.06 |
| medium | parse zerde diag | 885,734 / 814,276 / 847,940 | 801,716 / 773,518 / 799,707 | 0.91 to 0.95 |
| medium | parse zbor | 4,742,232 / 4,573,763 / 4,533,322 | 4,746,726 / 4,173,871 / 4,450,791 | 0.91 to 1.00 |
| large | parse zerde | 83,719,573 / 78,700,836 / 79,027,203 | 79,610,773 / 72,994,222 / 77,086,149 | 0.93 to 0.98 |
| large | parse zerde diag | 87,641,739 / 81,313,853 / 83,621,405 | 84,916,511 / 76,147,388 / 81,127,072 | 0.94 to 0.97 |
| large | parse zbor | 462,895,377 / 407,685,819 / 446,674,893 | 491,319,628 / 415,302,308 / 438,791,653 | 0.98 to 1.06 |

Notes:

- Rule: the tip's median is at most the base's median plus the base's spread (max minus min of its three runs). Every `parse zerde` and `parse zerde diag` row passes.
- `parse zerde` medians are 0.97 to 0.99 of the base. `parse zerde diag` is 0.75 to 0.97 of the base in all nine runs: the unwind-time path is cheaper than the push and pop it replaces.

## 2026-11-25 - e07eb8c

Changes since previous run: default-path fixes from `plans/api.md` (item i). The writer emits field names and enum names as bytes built at compile time, with no UTF-8 check on each write. The reader decides strict mode and the `max_items` count at compile time when the config does not name them. `Header` is a `packed struct`, so the head read no longer stalls on copying its byte fields.

Base is `03beb0e`, as in the `52757c8` entry; tip is `e07eb8c`. Environment: `Linux x86_64` (WSL2, 24 cores, AMD Ryzen 9 9900X, AVX-512, shared), Zig `0.17.1`. Command: `zig build bench-cbor -Doptimize=ReleaseFast` under one `flock`, three runs each, alternating base and tip. Load average was 2 to 9. The zbor rows are the control.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 2,737 / 2,905 / 3,046 | 3,138 / 2,624 / 2,624 | 0.86 to 1.15 |
| small | parse zbor | 16,480 / 16,708 / 15,831 | 16,342 / 14,443 / 13,587 | 0.86 to 0.99 |
| small | write zerde | 1,199 / 1,286 / 1,161 | 1,182 / 998 / 995 | 0.78 to 0.99 |
| small | write zbor | 2,610 / 2,700 / 2,210 | 2,048 / 1,913 / 1,890 | 0.71 to 0.86 |
| small | roundtrip zerde | 4,608 / 4,393 / 4,374 | 4,151 / 3,796 / 3,812 | 0.86 to 0.90 |
| small | roundtrip zbor | 22,440 / 20,577 / 18,929 | 17,167 / 17,765 / 16,544 | 0.77 to 0.87 |
| medium | parse zerde | 886,699 / 897,572 / 837,354 | 754,697 / 759,237 / 742,997 | 0.85 to 0.89 |
| medium | parse zbor | 5,373,218 / 4,765,301 / 4,176,380 | 4,167,966 / 4,217,379 / 4,207,232 | 0.78 to 1.01 |
| medium | write zerde | 356,618 / 344,253 / 327,816 | 308,620 / 311,377 / 308,507 | 0.87 to 0.94 |
| medium | write zbor | 665,063 / 629,311 / 548,007 | 553,021 / 559,957 / 544,593 | 0.83 to 0.99 |
| medium | roundtrip zerde | 1,200,194 / 1,227,489 / 1,098,313 | 1,076,649 / 1,062,515 / 1,058,862 | 0.87 to 0.96 |
| medium | roundtrip zbor | 5,336,405 / 6,622,170 / 4,924,361 | 4,949,196 / 4,956,106 / 4,896,021 | 0.75 to 0.99 |
| large | parse zerde | 92,592,139 / 93,008,352 / 78,663,525 | 75,675,615 / 81,483,115 / 73,670,542 | 0.82 to 0.94 |
| large | parse zbor | 488,093,452 / 474,957,205 / 444,747,143 | 425,097,169 / 426,684,059 / 411,353,677 | 0.87 to 0.92 |
| large | write zerde | 35,065,212 / 35,463,255 / 32,371,763 | 31,607,771 / 30,862,703 / 30,869,389 | 0.87 to 0.95 |
| large | write zbor | 66,382,932 / 57,887,509 / 55,213,993 | 58,777,924 / 60,926,332 / 54,024,003 | 0.89 to 1.05 |
| large | roundtrip zerde | 126,515,395 / 109,723,623 / 111,240,588 | 113,916,387 / 111,864,574 / 103,873,126 | 0.90 to 1.02 |
| large | roundtrip zbor | 575,636,419 / 523,234,138 / 485,720,385 | 531,001,344 / 513,557,351 / 486,998,843 | 0.92 to 1.00 |

Notes:

- Every zerde row is at or below the base except two pairs: one small parse run (1.15; its pair ran just after load 9) and one large roundtrip run (1.02). Every other pair meets the plan's acceptance limits (write within 1.10, parse within 1.05). zbor moved 0.71 to 1.05 on the same runs, so the base runs were slowed too.
- A standalone probe pinned to one core (`taskset -c 3`) took the best of 15 repetitions of the same payload. Tip against base: small write 970 to 977 ns against 1,001 to 1,333 ns; small parse 2,470 to 2,482 ns against 2,495 to 2,561 ns; large write 41.5 ms against 42.5 to 42.7 ms; large parse 87.6 to 89.2 ms against 86.4 to 87.4 ms (1.00 to 1.03 round by round).

## 2026-11-25 - 52757c8

The whole branch against its base, on the default path (no new option set).

Base is `03beb0e` (`origin/zig-0.17`); tip is `52757c8` (`fix/library-review`). Environment: `Linux x86_64` (WSL2, 24 cores, shared), Zig `0.17.1`. Command: `zig build bench-cbor -Doptimize=ReleaseFast` under one `flock`, three runs each, alternating base and tip suite by suite. Load average was 2 to 10. The comparison library's rows control for machine load.

The repeated-key change (`5870942`) adds a key record to an untyped read and to each unknown member that a typed read skips. MessagePack and BSON also walk each skipped value. This payload has no unknown members and these rows read no untyped value, so none of that cost shows here. The `5870942` entry in `bench/JSON.md` gives the untyped cost.

| Scenario | Row | Base ns/op (3 runs) | Tip ns/op (3 runs) | Tip / base |
| --- | --- | ---: | ---: | ---: |
| small | parse zerde | 2,871 / 2,576 / 2,545 | 3,704 / 3,190 / 3,152 | 1.24 to 1.29 |
| small | parse zbor | 14,397 / 13,678 / 13,505 | 15,650 / 14,026 / 13,519 | 1.00 to 1.09 |
| small | write zerde | 1,032 / 1,036 / 1,014 | 2,178 / 1,681 / 1,637 | 1.61 to 2.11 |
| small | write zbor | 2,052 / 1,945 / 1,919 | 2,072 / 1,914 / 1,877 | 0.98 to 1.01 |
| small | roundtrip zerde | 3,804 / 3,693 / 3,637 | 5,535 / 5,025 / 5,033 | 1.36 to 1.45 |
| small | roundtrip zbor | 17,780 / 16,714 / 16,519 | 17,487 / 17,032 / 16,384 | 0.98 to 1.02 |
| medium | parse zerde | 799,794 / 787,411 / 777,556 | 951,972 / 936,934 / 930,515 | 1.19 to 1.20 |
| medium | parse zbor | 4,441,216 / 4,080,208 / 4,080,617 | 4,195,665 / 4,452,784 / 4,034,856 | 0.94 to 1.09 |
| medium | write zerde | 357,129 / 324,543 / 321,198 | 475,163 / 498,835 / 467,529 | 1.33 to 1.54 |
| medium | write zbor | 553,657 / 555,782 / 545,388 | 560,979 / 560,402 / 544,394 | 1.00 to 1.01 |
| medium | roundtrip zerde | 1,120,124 / 1,114,270 / 1,100,376 | 1,462,837 / 1,491,129 / 1,449,539 | 1.31 to 1.34 |
| medium | roundtrip zbor | 5,389,083 / 4,931,104 / 4,939,238 | 5,227,493 / 5,159,146 / 4,821,192 | 0.97 to 1.05 |
| large | parse zerde | 81,499,614 / 77,632,275 / 76,799,577 | 98,297,260 / 95,834,089 / 91,620,769 | 1.19 to 1.23 |
| large | parse zbor | 444,759,306 / 434,793,866 / 402,923,170 | 437,628,691 / 418,256,706 / 397,334,635 | 0.96 to 0.99 |
| large | write zerde | 34,868,052 / 33,124,857 / 32,230,361 | 52,222,203 / 48,076,968 / 47,129,465 | 1.45 to 1.50 |
| large | write zbor | 61,724,796 / 53,888,883 / 53,319,087 | 59,008,642 / 54,342,611 / 54,062,096 | 0.96 to 1.01 |
| large | roundtrip zerde | 116,518,666 / 110,060,465 / 108,862,282 | 153,673,572 / 143,130,211 / 142,517,663 | 1.30 to 1.32 |
| large | roundtrip zbor | 555,008,799 / 491,674,360 / 484,758,130 | 536,255,392 / 492,654,241 / 477,767,420 | 0.97 to 1.00 |

Notes:

- Every zerde row is slower in every pair: parse 1.19 to 1.29, write 1.33 to 2.11, roundtrip 1.30 to 1.46; zbor stayed within 0.94 to 1.09. The write regression is the largest default-path cost of the branch. A comptime gather parameter (which removes the one optional branch of `emitBytes` and `emitRaw`) did not move the write rows (small: 1,643 to 1,675 ns against 1,686 to 1,707 ns), so it was not committed. These runs do not show which write change causes the cost.
- `plans/api.md` lists this under "Default-path cost".

## 2026-11-23 - 4881395

Changes since previous run:

- reads validate text as UTF-8, check a length against the bytes left, record unknown map keys for a duplicate check, and match a struct key before validating it; the map is read through `nextObjectFieldIndex` with integer keys
- an integer field refuses a float, tags other than 55799 are refused, and a skipped value is walked with a depth bound

Environment for this entry: `Linux x86_64`, Zig `0.17.1`. "Before" is `6e4bf79`, built and run on the same machine in the same session; compare only the two columns of this entry. Command: `zig build bench-cbor -Doptimize=ReleaseFast`, one run each.

| Operation | Scenario | Before zerde ns/op | After zerde ns/op | Change |
| --- | --- | ---: | ---: | ---: |
| parse | small | 6064.34 | 7205.65 | +18.8% |
| parse | medium | 1681485.84 | 1659759.61 | -1.3% |
| parse | large | 193767058.05 | 175726440.29 | -9.3% |
| write | small | 2962.43 | 2604.94 | -12.1% |
| write | medium | 757547.02 | 783635.11 | +3.4% |
| write | large | 85328802.81 | 84677747.56 | -0.8% |
| roundtrip | small | 9619.30 | 9936.19 | +3.3% |
| roundtrip | medium | 2833846.68 | 2422839.82 | -14.5% |
| roundtrip | large | 279455937.58 | 258466240.68 | -7.5% |

Notes:

- the write path moved by up to 12% on code that did not change for this payload, so changes under about 12% are within this machine's run-to-run noise
- the small parse case (+18.8%) is outside that noise, and the medium and large cases do not show it. The likely cause, not profiled, is the per-string UTF-8 check and per-document setup, which weigh most on a small document.
- the payload has no unknown keys, so the duplicate check records nothing; a repeat run on the benchmark machine would settle the small parse case

## 2026-04-20 - 49d8ca8

Changes since previous run:

- added the first CBOR benchmark harness and `bench-cbor` build step
- parse measures `zerde` against `zbor` on the same canonical CBOR document per scenario
- the `zbor` parse timing includes `DataItem.new(...)` because that validation wrapper is part of its public typed parse path
- write and roundtrip use each library's own CBOR output size because the two serializers do not emit the exact same document

### Parse

| Scenario | Parse Size | Iterations | zerde ns/op | zerde MiB/s | zbor ns/op | zbor MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,936 B | 1000000 | 2963.69 | 944.76 | 24204.02 | 115.68 | `zerde` 8.17x faster |
| medium | 806,470 B | 1000 | 934998.21 | 822.58 | 8219954.67 | 93.57 | `zerde` 8.79x faster |
| large | 79,925,027 B | 100 | 91059739.59 | 837.06 | 796041867.08 | 95.75 | `zerde` 8.74x faster |

### Write

| Scenario | zerde Size | zbor Size | Iterations | zerde ns/op | zerde MiB/s | zbor ns/op | zbor MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,936 B | 2,880 B | 1000000 | 1700.21 | 1646.85 | 2925.42 | 938.87 | `zerde` 1.72x faster |
| medium | 806,470 B | 796,256 B | 1000 | 491605.00 | 1564.49 | 941530.54 | 806.53 | `zerde` 1.91x faster |
| large | 79,925,027 B | 78,933,633 B | 100 | 50543477.08 | 1508.06 | 91421371.67 | 823.41 | `zerde` 1.81x faster |

### Roundtrip

| Scenario | zerde Size | zbor Size | Iterations | zerde ns/op | zerde MiB/s | zbor ns/op | zbor MiB/s | Relative |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| small | 2,936 B | 2,880 B | 1000000 | 4737.94 | 1181.94 | 30631.48 | 179.33 | `zerde` 6.46x faster |
| medium | 806,470 B | 796,256 B | 1000 | 1403336.92 | 1096.12 | 10050243.33 | 151.11 | `zerde` 7.16x faster |
| large | 79,925,027 B | 78,933,633 B | 100 | 139319860.41 | 1094.21 | 999369348.75 | 150.65 | `zerde` 7.17x faster |

### Notes

- `zbor` emits a slightly smaller document on this workload, but `zerde` still wins write throughput in all three scenarios.
- The biggest CBOR gap is parse and roundtrip, where the baseline's required `DataItem` validation step shows up clearly in the end-to-end numbers.
