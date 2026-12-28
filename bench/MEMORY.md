# Allocation Benchmark

This file is a running log of allocation benchmark results for `zerde`.

Unlike the timing logs, this benchmark is `zerde`-only: it measures allocation
count, total allocated bytes, and peak live bytes for parse, write, and
roundtrip paths across the supported formats.

## Environment

- Machine: `Apple M1 Ultra`
- OS: `Darwin 25.3.0 arm64`
- Zig: `0.16.0`
- Command: `zig build bench-memory -Doptimize=ReleaseFast`

## Workload

The allocation benchmark reuses the same mixed nested small/medium/large
payloads as the timing harness in `bench/common.zig`.

For each format it records:

- owned typed parse
- aliased parse when the format supports it
- write
- roundtrip (`typed -> bytes -> typed`)

The large scenario sizes differ by format because each writer emits its own
canonical representation.

## 2026-12-28 - b097446

Changes since previous run: a TOML array takes the room of several items when the next one is a scalar, so a parse resizes its lists some hundred times and not some hundred thousand times. A YAML read keeps no list of the lines of the input, so a parse allocates 16% to 21% less, and an aliased one 18% to 33% less. A write into a growing buffer reserves by the pieces that the writer hands over, so the size of the last buffer moved for TOML and ZON, and the bytes that are written did not.

Base is `75ae4ff`; tip is `b097446`. Command: `zerde-bench memory` on a `zig build -Doptimize=ReleaseFast`, with the large case cut to 100,000 events or logs in place of 450,000. The parse, aliased parse and write rows that moved are listed, and the roundtrips follow from them. Every other row is the same.

| Row | Base: allocations, remaps, allocated, peak | Tip: allocations, remaps, allocated, peak |
| --- | --- | --- |
| ZON small write | 1, 6, 4,257 B, 4,257 B | 1, 6, 4,352 B, 4,352 B |
| ZON medium write | 1, 20, 1,320,404 B, 1,320,404 B | 1, 20, 1,357,353 B, 1,357,353 B |
| ZON large write | 1, 28, 33,831,291 B, 33,831,291 B | 1, 28, 34,773,654 B, 34,773,654 B |
| TOML small parse | 205, 77, 24,424 B, 24,308 B | 205, 29, 24,424 B, 24,308 B |
| TOML small parse aliased | 163, 56, 27,224 B, 23,396 B | 159, 12, 27,096 B, 23,396 B |
| TOML small write | 1, 6, 4,496 B, 4,496 B | 1, 5, 3,006 B, 3,006 B |
| TOML medium parse | 32,339, 9,374, 4,938,428 B, 4,938,312 B | 32,339, 232, 4,938,428 B, 4,938,312 B |
| TOML medium parse aliased | 18,402, 9,302, 5,554,142 B, 4,737,994 B | 18,386, 176, 5,511,710 B, 4,737,994 B |
| TOML medium write | 1, 19, 916,775 B, 916,775 B | 1, 19, 956,574 B, 956,574 B |
| TOML large parse | 703,871, 200,966, 115,028,207 B, 115,028,091 B | 703,871, 368, 115,028,207 B, 115,028,091 B |
| TOML large parse aliased | 401,339, 200,869, 133,443,138 B, 110,705,614 B | 401,323, 287, 133,442,626 B, 110,705,614 B |
| TOML large write | 1, 27, 23,487,651 B, 23,487,651 B | 1, 26, 16,360,323 B, 16,360,323 B |
| YAML small parse | 156, 75, 29,327 B, 27,312 B | 155, 69, 24,575 B, 24,575 B |
| YAML small parse aliased | 124, 55, 33,008 B, 27,312 B | 121, 51, 27,120 B, 23,920 B |
| YAML medium parse | 36,085, 18,401, 7,974,586 B, 7,525,968 B | 36,084, 18,381, 6,500,170 B, 6,500,170 B |
| YAML medium parse aliased | 27,569, 18,328, 9,133,208 B, 7,525,968 B | 27,598, 18,278, 6,734,560 B, 6,386,496 B |
| YAML large parse | 784,846, 401,777, 180,311,713 B, 170,638,224 B | 784,845, 401,749, 142,516,753 B, 142,516,753 B |
| YAML large parse aliased | 602,516, 401,581, 222,250,096 B, 170,638,224 B | 602,550, 401,518, 148,657,984 B, 140,099,072 B |

## 2026-12-22 - 3e20163

Changes since previous run: TOML and YAML reads build a document tree of one design (`src/document.zig`), and YAML sequence items are written with the padding that lines them up. Base is `faf2ac7`; tip is `3e20163`. Command: `taskset -c 21 zerde-bench memory` on a `zig build install -Doptimize=ReleaseFast` binary, one run each. Environment: `Linux x86_64` (WSL2), Zig `0.17.1`.

The owned reads and the writes of every other format allocate what they did before. The `parse aliased` rows do not compare with those of earlier entries: the harness now reads into an arena, as an aliased read requires, which resizes a block in place less often than the page allocator, and it does not call `zerde.free` on the borrowed value.

| Row | Base: allocations, allocated, peak | Tip: allocations, allocated, peak |
| --- | --- | --- |
| TOML small parse | 247, 26,760 B, 20,452 B | 206, 21,432 B, 21,172 B |
| TOML medium parse | 32,381, 4,071,852 B, 4,065,544 B | 32,340, 4,139,276 B, 4,139,016 B |
| TOML large parse | 3,153,913, 452,634,276 B, 452,627,968 B | 3,153,872, 459,833,348 B, 459,833,088 B |
| YAML small parse | 156, 27,551 B, 25,536 B | 156, 28,591 B, 26,576 B |
| YAML medium parse | 36,085, 8,246,954 B, 7,798,336 B | 36,085, 8,504,826 B, 8,056,208 B |

## 2026-11-25 - 52757c8

The whole branch against its base, on the default path (no new option set). Base is `03beb0e` (`origin/zig-0.17`); tip is `52757c8`. Command: `zig build bench-memory -Doptimize=ReleaseFast`, three runs each, alternating. Environment: `Linux x86_64` (WSL2), Zig `0.17.1`. The counts are the same in all three runs of a tree.

The repeated-key change (`5870942`) adds a key record for each unknown member that a typed read skips. The payload has none, so the typed reads allocate what they did before.

Every format except JSON allocates the same as the base. JSON makes the same allocation calls with fewer remaps and fewer bytes, because a rewritten string is measured and allocated once, at its exact length:

| JSON | Base: remaps, allocated, peak | Tip: remaps, allocated, peak |
| --- | --- | --- |
| small parse | 13, 3,483 B, 2,456 B | 7, 2,745 B, 2,329 B |
| small roundtrip | 19, 7,910 B, 6,883 B | 13, 7,172 B, 6,756 B |
| medium parse | 1,868, 856,829 B, 629,645 B | 30, 630,755 B, 629,563 B |
| medium roundtrip | 1,888, 2,220,874 B, 1,993,690 B | 50, 1,994,800 B, 1,993,608 B |
| large parse | 180,251, 76,698,913 B, 54,529,735 B | 47, 54,533,821 B, 54,529,653 B |
| large roundtrip | 180,282, 194,832,547 B, 172,663,369 B | 78, 172,667,455 B, 172,663,287 B |

## 2026-04-22 - ac2fe7e

Changes since previous run:

- added `bench-memory` as a dedicated allocation benchmark
- added allocator tracking for allocation calls, remaps, total allocated bytes, and peak live bytes
- measured owned parse, aliased parse when supported, write, and roundtrip across all benchmarked formats

### Highlights

- Binary and CBOR have the cheapest aliased parse path: `3` allocations even on the large scenario, with peak live bytes dropping to about `34.4 MiB`.
- JSON's aliased parse meaningfully reduces large-parse overhead: allocation calls fall from `812,550` to `180,229`, and peak live bytes drop from `81,100,368 B` to `74,392,128 B`.
- BSON benefits heavily from aliasing on large parses: `1,262,552` allocation calls drop to `25`, with peak live bytes falling from `92,621,316 B` to `79,283,200 B`.
- MessagePack also benefits heavily from aliasing on large parses: `2,163,107` allocation calls drop to `900,580`, and peak live bytes fall from `69,595,851 B` to `52,265,036 B`.
- ZON currently has no aliased parse mode, and its large text parse is the most allocation-heavy in the set at `1,884,817,336 B` total allocated and `959,034,162 B` peak live bytes.
- TOML and YAML still pay substantial parse-time memory costs on the large scenario even with aliased string fields, which suggests their parser/document-index layers dominate more than final string ownership.

### Large Parse

| Format | Parse Size | Owned Allocs | Owned Allocated | Owned Peak | Aliased Allocs | Aliased Allocated | Aliased Peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| binary | 30,448,108 B | 812,528 | 47,312,693 B | 47,312,693 B | 3 | 36,055,808 B | 36,055,808 B |
| JSON | 112,803,589 B | 812,550 | 163,154,529 B | 81,100,368 B | 180,229 | 154,780,908 B | 74,392,128 B |
| ZON | 107,850,184 B | 1,713,126 | 1,884,817,336 B | 959,034,162 B | n/a | n/a | n/a |
| CBOR | 79,925,027 B | 812,528 | 47,312,693 B | 47,312,693 B | 3 | 36,055,808 B | 36,055,808 B |
| BSON | 118,617,999 B | 1,262,552 | 159,344,365 B | 92,621,316 B | 25 | 142,687,456 B | 79,283,200 B |
| MessagePack | 72,255,694 B | 2,163,107 | 69,595,851 B | 69,595,851 B | 900,580 | 52,265,036 B | 52,265,036 B |
| TOML | 72,232,635 B | 3,154,124 | 912,222,532 B | 452,627,968 B | 1,801,494 | 892,908,355 B | 433,313,791 B |
| YAML | 132,592,435 B | 3,514,886 | 1,092,162,548 B | 755,567,552 B | 2,702,360 | 1,081,399,312 B | 755,567,552 B |

### Large Write And Roundtrip

| Format | Write Allocated | Write Peak | Roundtrip Allocated | Roundtrip Peak |
| --- | ---: | ---: | ---: | ---: |
| binary | 111,697,746 B | 62,078,867 B | 159,010,439 B | 84,560,077 B |
| JSON | 382,815,355 B | 212,700,473 B | 545,969,884 B | 212,700,473 B |
| ZON | 347,627,699 B | 193,146,640 B | 2,232,445,035 B | 1,074,922,199 B |
| CBOR | 240,226,269 B | 133,479,880 B | 287,538,962 B | 133,479,880 B |
| BSON | 355,854,126 B | 355,854,126 B | 515,198,491 B | 448,475,442 B |
| MessagePack | 249,341,676 B | 138,544,671 B | 318,937,527 B | 152,722,713 B |
| TOML | 279,941,127 B | 155,550,047 B | 1,192,163,659 B | 545,958,052 B |
| YAML | 576,422,788 B | 320,260,337 B | 1,668,585,336 B | 947,723,813 B |

### Notes

- Aliased parse helps most when the format exposes raw byte or string spans directly from the input buffer.
- For large text formats, write and roundtrip are dominated by output-buffer growth and format-specific parse indexing rather than by final typed-value ownership alone.
- This benchmark is meant to track memory behavior over time. It complements the timing logs but does not replace them.
