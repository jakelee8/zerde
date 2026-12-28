# zerde

`zerde` is a comptime-specialized serialization framework for Zig.

Point it at a Zig type and a format, and it generates a typed serializer or
deserializer for that exact combination.

What you get:

- one typed API across JSON, ZON, TOML, YAML, CBOR, BSON, MessagePack, and binary
- fast read and write paths without a required runtime value tree
- an optional `zerde.Value` tree for transcoding and schema-less tooling
- per-type and per-call customization for field renames and wire-shape policy
- owned, arena-backed, and aliased slice parse entrypoints
- corpus-backed, property-tested, and fuzz-hardened format coverage
- wasm/WASI pointer+length helpers for moving typed values across JS boundaries and parsing JSON, ZON, YAML, MessagePack, and other format payloads inside the module

The documentation has four parts besides this page:

- [docs/schema.md](docs/schema.md): how a type says what it looks like on the wire. Options, unions, optional fields, bounds, extras, hooks, reflection.
- [docs/formats.md](docs/formats.md): what each format writes, what its reader accepts and refuses, modes, limits, `Raw` items and canonical JSON.
- [docs/streaming.md](docs/streaming.md): pull readers and value writers, resumable reads and writes, and the fixed wire layout.
- [docs/design.md](docs/design.md): the rules that every format follows, the reasons for the main decisions, and the rejected alternatives.

```zig
const std = @import("std");
const zerde = @import("zerde");

const StrawHat = struct {
    name: []const u8,
    bounty: u32,
    role: enum { captain, navigator, cook, shipwright },

    pub const serde = .{
        .rename_all = .snake_case,
    };
};

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const crew_mate = StrawHat{
        .name = "Franky",
        .bounty = 394_000_000,
        .role = .shipwright,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try zerde.serialize(zerde.json, &out.writer, crew_mate);

    var decoded = try zerde.parseSliceOwned(zerde.json, StrawHat, allocator, out.written());
    defer decoded.deinit();

    std.debug.print("{s}\n", .{out.written()});
}
```

## Formats

| Format | Serialize | Reader deserialize | Slice deserialize | Aliased slice parse | Notes |
| --- | --- | --- | --- | --- | --- |
| Binary | yes | yes | yes | yes | Schema-driven compact binary format |
| BSON | yes | yes | yes | yes | Typed BSON path |
| MessagePack | yes | yes | yes | yes | Typed MessagePack path |
| JSON | yes | yes | yes | yes | Fully typed fast path, benchmarked against `std.json`; canonical form of RFC 8785 (JCS) |
| ZON | yes | yes | yes | no | Typed ZON path, benchmarked against `std.zon`; slice parse currently owns decoded strings |
| TOML | yes | yes | yes | yes | Reads TOML 1.1, writes TOML 1.0: see [What the TOML and YAML readers accept](docs/formats.md#what-the-toml-and-yaml-readers-accept) |
| CBOR | yes | yes | yes | yes | Default write, or the deterministic encoding of RFC 8949 §4.2.1 (`WriteConfig.deterministic`); lenient or strict read |
| YAML | yes | yes | yes | yes | A subset of YAML 1.2: see [What the TOML and YAML readers accept](docs/formats.md#what-the-toml-and-yaml-readers-accept) |

## WebAssembly / WASI

`zerde` is not limited to its compact binary transport in wasm.

The `zerde.wasm` helpers can:

- serialize typed Zig values into wasm-friendly pointer+length buffers
- parse JSON, ZON, YAML, MessagePack, and other supported payloads inside the module
- reserialize those typed values back into JSON, binary, or another format before handing bytes back to JS

```zig
const std = @import("std");
const zerde = @import("zerde");

const CrewManifest = struct {
    captainName: []const u8,
    bounty: u32,
    shipwright: bool,

    pub const serde = .{
        .rename_all = .snake_case,
    };
};

pub fn normalizeJson(allocator: std.mem.Allocator, input: []const u8) !zerde.wasm.OwnedBuffer {
    const manifest = try zerde.wasm.parseFormatWith(zerde.json, CrewManifest, allocator, zerde.wasm.sliceDescriptor(input), .{
        .rename_all = .snake_case,
    }, .{});
    defer zerde.free(allocator, manifest);

    return zerde.wasm.serializeFormatOwnedWith(zerde.json, allocator, manifest, .{
        .rename_all = .snake_case,
    }, .{});
}
```

A `zerde.wasm.Slice` of length 0 is empty input whatever its pointer, which may be 0. A pointer of 0 with any other length, as a failed allocation gives, is `error.NullPointer` from `zerde.wasm.bytesFromDescriptor` and every parse helper that takes a `Slice`. A serialize helper whose buffer cannot grow returns `error.OutOfMemory`.

Native format examples and browser-oriented wasm examples live in [`examples/`](examples), and you can build them with `zig build examples`.

## Install

Add `zerde` as a Zig dependency:

```sh
zig fetch --save git+https://github.com/jakelee8/zerde
```

`zig fetch --save` writes the resolved commit URL and the package hash to `build.zig.zon`. Keep the commit URL; do not replace it with a branch name.

Then import it from your `build.zig`:

```zig
const zerde_dep = b.dependency("zerde", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("zerde", zerde_dep.module("zerde"));
```

And from your Zig code:

```zig
const zerde = @import("zerde");
```

The package is one module, `zerde`, rooted at `src/root.zig`. It imports no third-party code. Zig analyzes only the formats you name, so a build that uses `zerde.json`, `zerde.cbor`, `zerde.typed`, `zerde.wire` or `zerde.reflect` compiles none of the others. The `toml`, `zbor` and `zbench` dependencies in `build.zig.zon` are lazy and serve only this repository's benchmarks. A consumer never fetches them. The package's `.paths` are `build.zig`, `build.zig.zon`, `LICENSE.md`, `README.md` and `src`, so `zig fetch` hashes only those. Keep any file `src/` needs inside `src/`.

## CLI

`zerde` also ships with a small transcoder for self-describing formats.

Build it with:

```sh
zig build transcode
```

Then use it like:

```sh
./zig-out/bin/zerde-transcode --from json --to yaml crew.json
```

It currently supports `json`, `zon`, `toml`, `yaml`, `cbor`, `bson`, and `msgpack`. `--canonical` with `--to json` writes RFC 8785 text (see [Canonical JSON](docs/formats.md#canonical-json-rfc-8785)); `--help` says which numbers it refuses. `--max-output BYTES` bounds the output (`error: OutputTooLarge`). Set it for input that is not trusted: YAML can take some 130 times the bytes of a JSON input and 260 times those of a MessagePack one. For BSON and `--canonical` it bounds the output and not the memory, because these writes build the document first.

When the input does not parse, or the output format cannot hold the value, it prints `error: NAME` to stderr, writes nothing to stdout and exits with status 1. The same rules hold for a write of a `zerde.Value`: an item of one format, such as a BSON ObjectId, has none in another (`error.NativeValue`), a null has no form in TOML (`error.TomlNullUnsupported`), an infinity or a NaN none in JSON (`error.NonFiniteFloat`), a key with a NUL byte none in BSON and ZON (`error.InvalidBsonKey`, `error.InvalidZonKey`), and text is UTF-8 everywhere (`error.InvalidUtf8`).

## Memory and ownership

| Call | Who owns the value | How to release it |
| --- | --- | --- |
| `parseSliceOwned`, `deserializeOwned` | an arena inside the result | `result.deinit()` |
| `parseSlice`, `deserialize` | your allocator, one allocation for each string and list | `zerde.free(allocator, value)` |
| `parseSliceAliased` | your arena and the input together | drop the arena, then the input |

- **Start with the `Owned` calls.** They release everything at once, and no field can be forgotten.
- `zerde.free` releases a value with the allocator that made it. A field that the input did not name holds a copy of its default, so `free` is right for it too.
- An aliased read copies as little as it can: a string without escapes is a slice of the input. So the allocator must be an arena, the value must not outlive the input, and it must never go to `zerde.free`, which would free the input's bytes. The same holds for a read with the option `borrow_strings`. A `[]u8` field is copied, since you may write to it.
- A read that fails releases what it allocated.
- A [resumable read](docs/streaming.md#resumable-reads) frees nothing when it fails, so it needs an arena or a fixed buffer.

## Untrusted input

A read of any bytes ends in a value or an error, in every format. These bounds hold without any option:

- At most 128 containers are open at once. A deeper input is an error (`error.JsonNestingTooDeep` and the same for each format), so it cannot exhaust the stack.
- Memory follows the input. A length that the input states is no reason to allocate: a list starts small and grows as its items arrive, so it takes at most the size of one item in memory for each item in the input, and the spare room of a growing list.
- An object that names a key twice is an error, at any depth, in skipped values too.
- Text is UTF-8, or the read is an error.

What you set for your own case:

- **The size of the input.** `limits.max_input_bytes` limits a read from a reader or a stream (16 MiB by default). A slice is in memory already, so measure it before you pass it; a ZON slice alone is bounded, at 128 MiB.
- **The size of a value.** `max_len`, `min_len`, `max` and `min` on a field ([bounds](docs/schema.md#bounds-and-check)) hold in every format, and a length is checked before its memory is allocated wherever the format states it first.
- **The size of the whole.** Every format takes `max_depth`, `max_items` and `max_string_len` in the `limits` of its read config ([limits](docs/formats.md#reader-modes-and-limits)). TOML and YAML build a tree of the document, which can take some 80 times its bytes.
- **Unknown fields.** They are skipped by default. `deny_unknown_fields` makes them an error.
- **One encoding only.** A strict CBOR read and `json.verifyCanonical` accept only the canonical form. Use one of them before you compare, hash or sign bytes that somebody else wrote. The bytes of the binary format, MessagePack and BSON are no canonical form.

`trusted_text` skips the UTF-8 check. Set it only for bytes that have been checked before.

What each reader refuses is in [docs/formats.md](docs/formats.md): [CBOR and JSON](docs/formats.md#what-the-cbor-and-json-readers-accept), [the binary format, MessagePack and BSON](docs/formats.md#what-the-binary-format-messagepack-and-bson-readers-accept), [TOML and YAML](docs/formats.md#what-the-toml-and-yaml-readers-accept) and [ZON](docs/formats.md#what-the-zon-reader-accepts). YAML is a subset: what it leaves out is an error and never read as something else. The inputs of common encoders that stay refused, with the reasons, are in [docs/design.md](docs/design.md#inputs-that-stay-refused).

## Customization

A type says how it is written in `pub const serde`, and a call can add to it:

```zig
const std = @import("std");
const zerde = @import("zerde");

const User = struct {
    firstName: []const u8,
    createdAt: i64,
    nickname: ?[]const u8,

    pub const serde = .{
        .rename_all = .snake_case,
        .deny_unknown_fields = true,
        .fields = .{
            .firstName = .{ .max_len = 64 },
            .createdAt = .{ .rename = "created_at_unix" },
        },
    };
};

pub fn main() !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();

    // The options of the types come first, then those of the format.
    try zerde.serializeWith(zerde.cbor, &out.writer, User{
        .firstName = "Franky",
        .createdAt = 42,
        .nickname = null,
    }, .{ .omit_null_fields = true }, .{ .deterministic = true });
}
```

A misspelled option is a compile error, and so is an option that the kind of a type does not have and a `fields` name that no type has. A general option of a call, such as `omit_null_fields`, is a policy for whatever the call reaches and compiles for every type, except `enum_repr = .name` over an enum field that has [`int_text`](docs/schema.md#integers-as-text). [docs/schema.md](docs/schema.md) has every option of a type, and [docs/formats.md](docs/formats.md#format-options) those of the formats.

## Performance

How many times faster than another Zig library, on the mixed nested documents of this repository (about 4 KB, 1 MB and 25 MB as JSON). Below 1.0, `zerde` is the slower one.

| Format | Compared with | Read | Write | History |
| --- | --- | ---: | ---: | --- |
| JSON | `std.json` | 1.9 | 1.9 | [JSON.md](bench/JSON.md) |
| CBOR | `zbor` | 5.8 to 6.1 | 1.8 to 1.9 | [CBOR.md](bench/CBOR.md) |
| MessagePack | `msgpack.zig` | 0.9 to 1.0 | 1.1 to 1.2 | [MSGPACK.md](bench/MSGPACK.md) |
| Binary | `bufzilla` | 4.2 to 4.7 | 2.6 to 2.9 | [BIN.md](bench/BIN.md) |
| TOML | `zig-toml` | 1.9 to 3.5 | 1.3 to 3.9 | [TOML.md](bench/TOML.md) |
| ZON | `std.zon` | 0.9 to 1.0 | 1.1 to 1.2 | [ZON.md](bench/ZON.md) |
| YAML | `zig-yaml` | 1.6 to 2.2 | 6.4 to 11.1 | [YAML.md](bench/YAML.md) |
| BSON | `zig-bson` | 10.4 to 18.3 | 7.5 to 9.5 | [BSON.md](bench/BSON.md) |

Measured on 2026-12-28 at `b097446` on an AMD Ryzen 9 9900X (Linux under WSL2) with Zig 0.17.1. Each figure compares the fastest iteration of three runs of `zerde-bench FORMAT`, by the method of the entry `2026-12-28 - b097446` in [TOML.md](bench/TOML.md). CBOR and BSON have no such entry, because no `zerde` row of them moved by more than 2% against `75ae4ff`. The rules of the comparison are in [bench/README.md](bench/README.md).

## Origin

This `zerde` is a fork of [leostera/zerde](https://github.com/leostera/zerde) by Leandro Ostera, and goes its own way. It keeps the name and the MIT licence of the original. Its interface differs, so a program written for the original needs changes. [CHANGELOG.md](CHANGELOG.md) lists the changes since version 0.1.0 under "Unreleased", with the breaking ones first.

The main differences:

- Every self-describing format reads what the common encoders of other languages write, where the declared type leaves one meaning for it. Some [inputs stay refused](docs/design.md#inputs-that-stay-refused).
- Options and limits have one shape in every format.
- CBOR has a deterministic write and a strict read, and JSON has the canonical form of RFC 8785.
- Values can be read and written in pieces, and decoded into a fixed layout in memory.
