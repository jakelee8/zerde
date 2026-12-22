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

Current benchmark snapshot on the repo's mixed nested workload:

- about `2.1x` faster than `std.json` on reads and `1.2x` faster on writes
- about `1.3x` faster than `std.zon` on reads and `1.1x` faster on writes
- about `1.7x` faster than `zig-toml` on reads and `1.1x` faster on writes
- about `8x` faster than `zbor` on reads and `1.8x` faster on writes
- about `2x` faster than `zig-yaml` on reads and `2.5x` faster on writes
- about `9x` faster than `zig-bson` on reads and `3x` to `4x` faster on writes
- about `4x` to `5x` faster than `bufzilla` on reads and `3x` to `4x` faster on writes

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
| TOML | yes | yes | yes | yes | A subset of TOML 1.0: see [What the TOML and YAML readers accept](#what-the-toml-and-yaml-readers-accept) |
| CBOR | yes | yes | yes | yes | Default write, or the deterministic encoding of RFC 8949 §4.2.1 (`WriteConfig.deterministic`); lenient or strict read |
| YAML | yes | yes | yes | yes | A subset of YAML 1.2: see [What the TOML and YAML readers accept](#what-the-toml-and-yaml-readers-accept) |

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
zig fetch --save git+https://github.com/jakelee8/zerde#feat/deterministic-cbor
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

Benchmark history and per-format runs live in [`bench/`](bench).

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

It currently supports `json`, `zon`, `toml`, `yaml`, `cbor`, `bson`, and `msgpack`. `--canonical` with `--to json` writes RFC 8785 text (see [Canonical JSON](#canonical-json-rfc-8785)); `--help` says which numbers it refuses.

When the input does not parse, or the output format cannot hold the value, it prints `error: NAME` to stderr, writes nothing to stdout and exits with status 1. The same rules hold for a write of a `zerde.Value`: a null or an object inside an array has no form in TOML (`error.TomlNullUnsupported`, `error.TomlInlineTableUnsupported`), an infinity or a NaN none in JSON (`error.NonFiniteFloat`), a key with a NUL byte none in BSON and ZON (`error.InvalidBsonKey`, `error.InvalidZonKey`), and text is UTF-8 everywhere (`error.InvalidUtf8`).

## Customization

`zerde` accepts configuration at two levels:

- call-site config passed to `serializeWith`, `deserializeWith`, `parseSliceWith`, or `parseSliceAliasedWith`
- per-type config through `pub const serde = .{ ... }`

Supported typed-layer options today:

- `rename_all`
- `omit_null_fields`
- `deny_unknown_fields`
- `field_order`: `.declaration`, `.length_first`, `.bytewise`, `.encoded_key` or `.utf16` (RFC 8785); when unset, the format chooses
- `declared_in_order`: the struct declares its fields in the order of their CBOR encoded keys: shorter text keys first, integer keys before text keys, ascending. The declaration is then the canonical order.
  - Any CBOR use of a type with a field out of that order is a compile error that names the first such field. `typed.declaredOrderFault` is the check, for use in a test.
  - A type with extras cannot declare it.
  - A strict CBOR read of the type is one merge walk over the fields and the keys. It resolves an absent field when the next key arrives, or at the end. It keeps no seen flags and makes no final pass over the fields after the last key.
  - A lenient read and every write behave as for any type.
  - For an input with two faults, the reported error can differ from that of a type without the option: a missing field is reported when the next key arrives, not at the end.
- per-field `rename`
- per-field `key`: an integer map key, for formats that allow one (CBOR)
- per-field `optional`: `.lenient` (the default), `.nullable` or `.absent`; see [Optional fields](#optional-fields)

An option that no code would look at is a compile error: a misspelled name (`deny_unknown_field`), `serde.fields` of a field that the type does not have, `optional` on a field that is not optional, and a bound that does not fit the field's type (`max` on a text). This holds for the `serde` of every type that the call reaches, for the call's own config and for the format's options, so a limit is never dropped in silence.

Pass format-level options as the last argument:

- CBOR `WriteConfig.deterministic` writes the core deterministic encoding of RFC 8949 §4.2.1: definite-length maps, fields in the bytewise order of their encoded keys, and the shortest exact float width. The field order is `field_order` `.encoded_key`, which gives the §4.2.1 order for any mix of text and integer keys. Equal values produce equal bytes, so the output can be hashed or signed. A deterministic write with another `field_order` is a compile error. The default write uses indefinite-length maps in declaration order. `serialize` is this default write, not the deterministic one; pass `.{ .deterministic = true }` to `serializeWith` for bytes that can be hashed or signed.
- JSON `WriteConfig.bytes` and `ReadConfig.bytes` choose how a `[N]u8` field is carried: `.string` (the default; raw bytes in a string), `.base64` (padded, RFC 4648 §4) or `.base64url` (unpadded, RFC 4648 §5). Reader and writer must agree.

Byte fields: a `[N]u8` field and a `zerde.ByteString` (`struct { bytes: []const u8 }`, for a length known only at run time) are native byte strings in CBOR, MessagePack, BSON and the binary format. A `[]const u8` field is a text string in every format. CBOR, JSON, MessagePack, BSON and the binary format refuse text that is not UTF-8 (`error.InvalidUtf8`), so bytes of another kind go in a byte field. A string literal (`*const [N:0]u8`) is text in CBOR, as a `[]const u8` is. In CBOR, MessagePack and BSON, a byte string reads only from a byte string and text only from text. JSON has no byte type, so a byte field reads in the configured `bytes` encoding. The `.string` encoding writes the raw bytes, so it refuses bytes that are not UTF-8.

```zig
// The same value always encodes to the same bytes.
try zerde.serializeWith(zerde.cbor, &out.writer, spec, .{}, zerde.cbor.WriteConfig{ .deterministic = true });

// A digest as base64 in JSON.
try zerde.serializeWith(zerde.json, &out.writer, record, .{}, .{ .bytes = .base64 });
```

Example:

```zig
const std = @import("std");
const zerde = @import("zerde");

const User = struct {
    firstName: []const u8,
    createdAt: i64,
    nickname: ?[]const u8,

    pub const serde = .{
        .rename_all = .snake_case,
        .fields = .{
            .createdAt = .{ .rename = "created_at_unix" },
        },
    };
};

pub fn main() !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();

    try zerde.serializeWith(zerde.json, &out.writer, User{
        .firstName = "Franky",
        .createdAt = 42,
        .nickname = null,
    }, .{
        .omit_null_fields = true,
    }, .{});
}
```

### Unions

A tagged union (`union(enum)`) is written in CBOR and JSON as its variant name when the variant has no payload. Otherwise it is written as a map with one entry: the name and the payload. The name follows `rename_all` and per-field `rename`, as for a struct field. A read accepts only those two forms: one entry with a known name, or a bare name for a variant without a payload. Other formats do not support unions and report this at compile time.

A variant can have an integer key like a struct field (`.fields = .{ .get = .{ .key = 2 } }`). A variant without a payload is then the bare integer. Any other variant is `{2: payload}`. Integer variant keys need a format with integer keys (CBOR). Text and integer keys can mix in one union.

An enum is written as its name by default (MessagePack and the binary format write its number). Set `pub const serde = .{ .enum_repr = .integer }` on the enum, or `.enum_repr = .integer` at the call site, to write its number instead. Such an enum reads only a number. An enum in name form reads a name or a number. A value of a non-exhaustive enum that has no name is written as its number in every format.

### Untagged unions

Some data has no tag: the next value is a number, a string, a list or a map, and that alone says which variant it is. `pub const serde = .{ .union_repr = .untagged }` on a union writes the payload alone and reads the variant from the kind of the value in the input. It is a property of the union type (a call-site `union_repr` is a compile error), and it works in CBOR and JSON, in the whole-input read, the resumable read and both writes. `Wire(T)` and tagged unions are unchanged.

```zig
const Scalar = union(enum) {
    none: void, // null
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};
const Item = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    object: zerde.SortedMap(Scalar),
    pub const serde = .{ .union_repr = .untagged };
};
```

The kinds are `null`, `bool`, `integer`, `float`, `string`, `bytes`, `array` and `object`. Each variant takes the kinds of its payload:

| payload | kind |
| --- | --- |
| `void` | null |
| `bool` | bool |
| an integer, a `packed struct`, an enum with `enum_repr = .integer` | integer |
| a float | float |
| an enum with `enum_repr = .name` | string (only: its number form is not a kind here); a non-exhaustive enum takes string and integer, since a value without a name is written as its number |
| `[]const u8` | string |
| `[N]u8`, `ByteString` | bytes; in JSON, which has no byte string, string |
| any other slice or array | array |
| a struct, a `SortedMap` | object |
| an untagged union | the kinds of its variants |
| a tagged union | per variant: string (integer for an integer key) for one without payload, object for any other |

Each kind may belong to at most one variant. A union that breaks this is a compile error that names the variants and the kind: two structs, `i32` and `i64`, `[]const u8` and `ByteString` in JSON. Keep the tagged form for such a union. A variant whose payload has no kind of its own is a compile error too: an optional (a `void` variant is the null), a pointer to one value, a `Raw`, a type with `zerdeDecode` or `zerdeEncode`, a tuple. `rename_all` on the union, and `rename` or `key` on a variant, are compile errors, since the variants have no names on the wire; `min`, `max`, `min_len`, `max_len` and `elem` apply to the payload. An optional of a union that takes null is a compile error, since `Some(null)` would read back as `none`. A call-site `enum_repr = .integer` can make a valid union overlap, by turning a name-form enum into an integer.

A number goes to a variant by its token, never by its value: in JSON a fraction or an exponent makes a float (`2` is an integer; `2.0`, `1e2` and `-0.0` are floats; `-0` is an integer), and in CBOR a head of major type 7 is a float. With an integer and a float variant, each token goes to its own variant, with one exception: an integer token that the integer variant's type cannot hold goes to the float variant (`300` for a `u8`, `-1` for a `u32`, `100000000000000000000` for an `i64`), as serde does, and it is rounded as any float is. That decision looks at the range of the variant's type alone, so an integer-repr enum or an integer with a bound (`max`) still refuses a value of its own type that it does not take (`error.InvalidEnumTag`, `error.ValueOutOfRange`). An integer variant read through `usize`, `isize` or a C integer type beside a float variant is a compile error, because its range, and so the variant that a number such as 2^40 goes to, would depend on the target. With only one of the number variants, it takes every number and reads it as a field of its type would: a float variant takes `3` as 3.0; an integer variant takes `2.0` and `1e2` in JSON (see "What the CBOR and JSON readers accept") and refuses `2.5` (`error.UnexpectedType`), and in CBOR it refuses a float (`f94000`) with `error.UnexpectedType`. Writers disagree on `2.0` (JavaScript and Go write `2`, Python writes `2.0`), so a union that must treat `2` and `2.0` as one number uses a float variant only, which takes both. A float variant writes a float token: CBOR already does (deterministic CBOR writes `2.0` as `f94000`), and JSON adds `.0` to a whole number (`2.0`, `-0.0`, `100000000000000000000.0`; `1e+21` and `1.5` are as ever). A plain float field is still written `2`. So JSON to CBOR to JSON through untagged unions keeps each number's variant. Paths that know no types (`resumable.Render`, `zerde.Value`, `json.valueWriter`, the transcoder) write a float `2.0` as `2`, and an untagged union that reads that JSON gets its integer variant. To keep the kind, read with a typed untagged union, or use a union with a float variant and no integer variant, which takes `2` as well.

A value that no variant takes is `error.UnexpectedType`, and with diagnostics `expected` is the kinds the union takes (plus `integer` when it has a float variant) and `found` is the kind of the value, also when the dispatched payload refuses it (an integer variant given `2.5`). A tagged union reports the kinds of its payload instead. The path has no segment for the variant. A CBOR tag is not a kind: `error.UnexpectedTag`, and tag 55799 is read through as for any typed value. The payload is read by the rules of its type, so strict CBOR, repeated keys, `SortedMap` order, bounds and limits hold inside it.

An untagged union opens no container, so it adds no nesting level where the bounds count one (`max_depth`, the region sizes of `wire`, the frames of a resumable read), and its variant names are in no key buffer or window size. `reflect.unionRepr(T)` and `reflect.variantKinds(T, cfg)` describe it. `plans/untagged-unions.md` has the design and its reasons.

### Packed structs

A `packed struct` is one integer in every format: its backing integer, as an enum is its number under `enum_repr = .integer`. It is written and read as that integer in CBOR, JSON, MessagePack, BSON, the binary format, TOML, YAML and ZON, and a list or an optional of them is a list or an optional of integers. An object where the integer is due is a type error, as for any integer field. A field of the type is one value and has no members of its own: any struct-only option in the packed type's own `serde` (`rename_all`, `fields`, `extras`, `omit_null_fields`, `deny_unknown_fields`, `field_order`, `declared_in_order`), and a bound (`min`, `max`, `max_len`) on a field that holds one, are compile errors. A packed struct with `zerdeEncode` or `zerdeDecode` keeps its hooks.

A read refuses a bit pattern the type does not define with `error.InvalidValue`: a set bit of a field named `_`, a field of an exhaustive enum type whose bits name no tag, and the same in each field of a nested packed struct. A number too wide for the backing integer is `error.IntegerOverflow`, as for any integer. The type's own `check` runs after that, as a struct's does, on the typed, resumable and wire reads. A write does not check the bits, as a write repeats no read-side check: a value built with a set `_` bit is written as it is and refused when read.

Two kinds of field are compile errors, in the packed struct and in each packed struct nested in it. A `packed union` field has members that are views of the same bits, so no field-by-field check can say which bit patterns it defines. A field whose width depends on the target (`usize`, `isize`, a C integer type, or an enum with one as its tag type) would make the integer differ between wasm32 and a 64-bit target.

On the wire (`wire.Wire(T)`) the backing integer is widened to the smallest of `u8`, `u16`, `u32` and `u64` that holds it, keeping its signedness (`packed struct(u3)` is a `u8`, `packed struct(i32)` an `i32` with its negative values). A backing integer of more than 64 bits is a compile error. `wire.fromWire` refuses a wire integer outside the backing integer's range and a pattern the type does not define with `error.InvalidValue`. A list of packed structs is not a scalar list: `fromWire` checks each element's bits, so it rebuilds the list in its arena.

### Optional fields

A plain `?T` field reads an absent field and `null` alike. It is written as `null` or, with `omit_null_fields`, left out. Three more cases are set in the type or per field:

- `.fields = .{ .x = .{ .optional = .nullable } }`: the field must be present and may be `null`. It is always written. An absent field is `error.MissingField`.
- `.fields = .{ .x = .{ .optional = .absent } }`: the field may be absent but not `null`. It is never written as `null`. An explicit `null` is `error.UnexpectedType`.
- a nested optional, `??T`, as a struct field: absent is the outer `null`, an explicit `null` is `.{ null }`, and the two are written differently (left out, or `null`). Outside a struct field, a nested optional is a compile error.

### What the CBOR and JSON readers accept

Both readers accept the well-formed forms of their format that a typed value can hold, whatever encoding the encoder chose. For CBOR (RFC 8949 §5.3) these are non-minimal heads, any float width, unsorted maps, and indefinite-length arrays, maps and strings. Reading does not change what a value writes as, so output stays deterministic. The readers do **not** accept every well-formed input. They refuse:

- text that is not UTF-8; a byte string for a text field or the reverse; a chunk of an indefinite string of the wrong type (CBOR). In JSON this includes a lone surrogate escape such as `"\udc00"`. It is grammatical (RFC 8259 §8.2) but has no UTF-8 form (`error.InvalidUnicodeSurrogate`).
- a float for an integer field in CBOR, MessagePack, BSON, YAML and TOML, even `1.0` (`error.UnexpectedType`): those formats have a float type of their own, and a float is not an integer in them. JSON has one number type, so whether a number is written `2` or `2.0` is the writer's choice, and a JSON integer field takes a whole number in any spelling: `2.0`, `1e2`, `12300e-2` and `-0.0` read as 2, 100, 123 and 0. The value is worked out from the digits and the exponent of the text and never from a binary64 value, so `100000000000000000000.0`, `9007199254740993.0` and `1e50` for a `u256` are exact, and `1.0000000000000001` is not 1. `1.5` and `1e-1` are `error.UnexpectedType`, and `256.0` for a `u8` is `error.IntegerOverflow`. `-0` is the number zero, so a `u8` field accepts it, as it accepts `-0.0`. An enum's number tag is read the same way (`1.0` reads the enum; a tag beyond 128 bits is `error.IntegerOverflow`). ZON takes a whole float literal for an integer field the same way, decided exactly from the literal's text (`2.0`, `1e2`, `1_000.0`, a hex float such as `0x1p4`); `1e100` for an `i64` is `error.IntegerOverflow`. A number too large for its float field is `error.FloatOutOfRange` in every format (`1e999`, not infinity).
- more than 128 open containers (`error.CborNestingTooDeep`, `error.JsonNestingTooDeep`), so a hostile input cannot exhaust the stack; and a CBOR length that claims more items than the input has bytes
- a CBOR map with two equal keys (`error.DuplicateField`). The check covers every map, including those in skipped values. Keys are equal as RFC 8949 §5.6.1 defines: `1` and `1.0` are different keys, `0.0` and `-0.0` are the same, and NaNs are the same when their significands match. Arrays, maps and tagged keys compare by value, so two spellings of one key are one key.
- a CBOR tag other than 55799 (self-described CBOR) around a value that a typed field reads (`error.UnexpectedTag`). A skipped value may carry any tag, unless `allowed_tags` restricts tags.
- an object or map that names a key twice, in every format and every read (typed or `zerde.value`), at any depth, including skipped values. The error is `error.DuplicateField`, except for ZON, which reports `error.ParseZon` from the Zig parser. A JSON name is compared as decoded text (`a` and `\u0061` are one name). A MessagePack string or number key is compared by its value, so `1` and `cc 01` are one key, and the integer `1` and the float `1.0` are two. An array, map or extension key is compared by its encoded bytes, so two spellings of one are two keys. RFC 8259 §4 leaves repeated names to the reader; zerde refuses them, as `std.json` does by default. A struct that denies unknown members without extras refuses the object at its first undeclared key (`error.UnknownField`), so a repeat of that key is never reached.
- in a dynamic `Value`: a JSON integer outside the range of `i128` (`error.InvalidNumber`); a float literal too large for a double (`error.FloatOutOfRange`); a CBOR map key that is not text (`error.UnexpectedType`); a tag (`error.UnexpectedTag`); and a simple value other than false, true and null (`error.UnexpectedToken`). A struct reads text and integer keys and skips a key of another type with its value.
- a JSON text that starts with a byte order mark

Numbers in the text formats other than JSON:

- TOML reads the whole TOML 1.0 number grammar: `_` between digits in integers, fractions and exponents (`1_000`, `1_000.5`, `1e1_0`), `inf`, `nan` and their signed forms, and `0x`, `0o` and `0b` integers. A leading zero in a decimal integer part (`0123`, `00.5`), `1.`, `.5`, `0X1`, a sign on a prefixed integer and an underscore anywhere but between two digits are refused. An integer outside the range of `i128` is `error.InvalidNumber`.
- YAML reads `.inf`, `+.inf`, `-.inf` and `.nan` (with the `Inf`, `INF`, `NaN` and `NAN` spellings of the YAML 1.2 core schema) as floats. A hex integer such as `0x1E` is an integer, though its digits include `e` and `E`; a hex float such as `0x1.8` is text. An integer outside the range of `i128` is `error.InvalidNumber`.
- A float too large for its float field is `error.FloatOutOfRange` in YAML, TOML and ZON, as in JSON, CBOR and MessagePack: it is never infinity. An `inf` literal is a value. In YAML and TOML a number too large for a double is `error.FloatOutOfRange` in every read that takes it, a dynamic `Value` and an integer field included; only a float field wider than `f64` reads it, since it reads a number from its text.
- TOML, YAML and `zerde.Value` write a float with a point or an exponent (`2.0`, `1e+39`; `-0.0`), so that it reads back as a float where the format has a separate integer. Infinity and NaN are `inf`, `-inf`, `nan` in TOML and `.inf`, `-.inf`, `.nan` in YAML.
- ZON refuses more than 128 open containers (`error.ZonNestingTooDeep`), more than 128 tokens that belong to Zig and not to ZON (`error.ParseZon`), and text that is not UTF-8, also when an escape such as `\xff` makes it so (`error.InvalidUtf8`). A `[N]u8` or a `ByteString` takes such a literal as its bytes, and is written that way. A skipped string is not decoded, so an escape in it is not checked.
- ZON decides whether a float literal is a whole number from the text of the literal (decimal, `_` allowed, or a hex float such as `0x1p4`), not from a binary128 value, so a literal with more digits than `f128` holds is not rounded.

### What the binary format, MessagePack and BSON readers accept

Each refuses more than 128 open containers (`error.BinaryNestingTooDeep`, `error.MsgpackNestingTooDeep`, `error.BsonNestingTooDeep`), so a hostile input cannot exhaust the stack. In the binary format a pointer counts as a container, since a recursive type would otherwise let the input choose the depth. The writers of the binary format and MessagePack do not count the levels, so they write a deeper value, which a read refuses.

A binary format item that takes no input (`struct {}`, or a pointer to one) costs the input nothing, so all lists of them in one read share `max_input_bytes`, an item counted with its memory and as one byte at least (`error.LengthOutOfBounds`).

The binary format writes an integer as a varint of at most 64 bits. A varint with a bit above 64 is `error.IntegerOverflow`. A longer spelling of a value (`80 80 00` for 0) is read, so these bytes are not a canonical form: do not compare or sign them as one.

The three refuse text that is not UTF-8 (`error.InvalidUtf8`), on read and on write. A read checks every string and key, those of skipped members too; an extension value and a byte string are not text. `trusted_text = true` in the `ReadConfig` or the `WriteConfig` of the format skips the check, for bytes that have been checked already: bytes that are not UTF-8 then pass as text.

MessagePack writes an enum as its number, whatever its `enum_repr`, so that stored data stays readable. A read takes a number or a name, and only a number for an enum with `enum_repr = .integer`.

A MessagePack extension value (a timestamp, for one) is skipped when it is in a member that no field declares. A typed or `zerde.value` read of one is `error.UnsupportedExtensionType`.

A BSON typed or `zerde.value` read takes the types double, string, document, array, binary, boolean, null, int32 and int64. A member that no field declares may be of any type the BSON specification defines (an ObjectId or a datetime, for example) and is skipped; a field or `zerde.value` that meets another type gives `error.UnsupportedBsonType`. The keys of an array are not checked.

### What the TOML and YAML readers accept

Both readers take a subset of their format and refuse the rest, so that nothing is read with data dropped or changed. The whole input must be UTF-8 (`error.InvalidUtf8`), and at most 128 containers may be open (`error.TomlNestingTooDeep`, `error.YamlNestingTooDeep`). The TOML parser holds only arrays to that bound: the tables of a dotted key or a header count where a read opens them, so a deeper path that no field takes is read past. A repeated key is `error.DuplicateField`.

TOML:

- tables (`[a.b]`), arrays of tables (`[[a]]`), dotted keys, bare and quoted (`"..."`) keys, basic strings, booleans, numbers as above, and arrays, which may span lines. Literal strings and inline tables are `error.UnsupportedTomlFeature`; multi-line strings and dates are errors too.
- a control character other than a tab, DEL included, in a string or a comment is `error.InvalidStringCharacter`, and a CR that no LF follows is `error.UnexpectedToken`.
- the table rules of TOML 1.0: a header names a table once, and never one that a dotted key made; a dotted key extends only tables that dotted keys made (`error.DuplicateField`).

YAML, one document:

- block mappings and block sequences, a sequence also at the column of its key; flow sequences on one line (`[1, [2], {}]`, a trailing comma allowed); the empty map `{}`; plain, `'single'` and `"double"` quoted scalars on one line, with every escape of YAML 1.2 §5.7; comments; one byte order mark; lines that end in LF, CRLF or CR; `---` before the content and `...` after it.
- `null`, `Null`, `NULL`, `~` and nothing are null. `true`, `True`, `TRUE`, `false`, `False` and `FALSE` are booleans. `y`, `yes`, `on`, `n`, `no` and `off`, in any case and without quotes, are text that a `bool` field also reads, as go-yaml v3 does.
- anchors, aliases, tags, block scalars (`|`, `>`), flow mappings, complex keys (`? `), directives, a second document and a node that starts with `%`, `@` or a backtick are `error.UnsupportedYamlFeature`, as is a pair inside a flow sequence (`[a: 1]`).
- anything after a value but a comment is `error.UnexpectedToken`, as are a plain scalar that holds `: ` and one that starts with `,`, `]`, `}` or `- `. A line that no mapping or sequence takes, which includes the second line of a scalar over two lines, is `error.InvalidYamlIndentation`, as is a tab in the indentation. A control character other than a tab, DEL included, is `error.InvalidYamlCharacter`.

What the writers put out reads back equal, and text that is not UTF-8 is `error.InvalidUtf8`, also in a byte array or a `ByteString`, since a document holds text only:

- the YAML writer quotes a string or key that would read as anything but a string (`".nan"`, `"0x1E"`, `"1e999"`), that starts with an indicator or a space, or that is a bool word, which YAML 1.1 parsers take for a bool. It escapes control characters, U+2028, U+2029 and U+FEFF. It writes a struct without written fields as `{}` (nothing at the root, so a root `?struct` without written fields reads back as null), and indents by `indent_width`, at least 2.
- the TOML writer escapes control characters, DEL included. TOML has no null, so an optional that is null is left out with `omit_null_fields` and is `error.TomlNullUnsupported` otherwise. An empty list of structs is `error.EmptyTomlArrayOfTables`. A list of lists of structs does not compile.
- both writers refuse an integer outside the range of `i128` (`error.IntegerOverflow`) and more than 128 open containers (`error.TomlNestingTooDeep`, `error.YamlNestingTooDeep`), as the readers do.

### Bounds and `check`

A field can carry bounds in `serde.fields` (type or call site). `.min_len` and `.max_len` bound the length of text, a `ByteString`, a `Raw` item or an array slice. `.min` and `.max` bound an integer. Bounds also apply to the value inside an optional. A length is checked before its memory is allocated wherever the format states it first (a CBOR definite array or string). An indefinite CBOR array or a JSON array is counted as it is read and stops at `max_len`. A violation is `error.LengthOutOfBounds` or `error.ValueOutOfRange`.

A `Raw` field (or an optional `Raw`, or the elements of an array of them through `.elem`) can also carry `.validate = fn (allocator, bytes) !void`. It runs on the item's own bytes after the read has checked them and their length. Use it for a rule the read cannot know, such as a rule on the item's content (a checksum, a name format). Its error is the read's error. It reads the item with a pull reader of the format (`cbor.pullReader(allocator, bytes, .{})`) and `reader.next()`, so the rule stays in the caller's code. `.validate_bytes` states the most bytes the validator allocates for one item. A read runs the validator on a block of that size, taken from the allocator the read has and given back after the call, so a validator that needs more fails with `error.OutOfMemory`, in a typed read too, where a test finds an understated bound. Without it a typed read passes its own allocator. A wire read (`wire.decode`, `wire.decodeInto`, `wire.Resumable`, `wire.StreamResumable`) requires it for any `validate`, with `0` for a validator that allocates nothing: it is a compile error otherwise, because the validator's memory comes from a region that the size functions reserve and no function can derive what a function pointer allocates. `cbor.validateScratch(n)` is what `cbor.validate` takes for an item of at most `n` bytes, `cbor.pullReaderScratch(cfg, n)` and `json.pullReaderScratch(cfg, n)` what a validator takes that reads the item with `pullReader(allocator, bytes, cfg)` (the reader's own object is some 8 KB), so a field can state `.validate_bytes = zerde.cbor.pullReaderScratch(.{}, 64)` beside `.max_len = 64` without guessing. Like the other bounds, it runs on read only. On a field that is not a `Raw`, it is a compile error. Which tags, map keys and simple values may appear is not such a rule: the read options `allowed_tags`, `allowed_key_kinds` and `allowed_simple_values` (see [Reader modes and limits](#reader-modes-and-limits)) decide it, with no validator.

`.elem` bounds each element of an array field. `.keys = .{ .max_len = 8, .elem = .{ .min_len = 1, .max_len = 1024 } }` allows at most eight keys of one to 1,024 bytes each. `.spans = .{ .elem = .{ .min = 0, .max = 65535 } }` bounds every integer. An `elem` can have its own `elem` for an array of arrays, and it applies inside an optional element. Each element is checked as it is read, with the same errors, and a chunked CBOR text element stops at its bound. For a rule across fields, a struct declares `pub fn check(self: T) !void`. It runs once the struct is read, and its error is returned unchanged. Both are read-side checks: the writer does not repeat them, since a sender does not re-validate its own output. Other bounds apply to the field's own value, not to the elements of an array.

```zig
const Revision = struct {
    key: zerde.ByteString,
    level: u8,

    pub const serde = .{ .fields = .{ .key = .{ .max_len = 1024 }, .level = .{ .min = 1, .max = 9 } } };
    pub fn check(self: Revision) error{Invalid}!void {
        if (self.level == 9 and self.key.bytes.len == 0) return error.Invalid;
    }
};
```

### Extras

A struct can collect the members it does not declare. `pub const serde = .{ .extras = "rest" }` names a field of type `cbor.Raw` or `json.Raw` (an empty map when there are none) or an optional one (null when there are none). The extras are one map item of the format. The field is not itself a member, so a key spelled `rest` is just another extra. Unknown members go to it instead of being skipped or refused by `deny_unknown_fields`. Their keys must be text (`error.UnexpectedType` otherwise), and their values are checked and kept as read, by the read's mode and limits. A declared member never lands in it.

In CBOR the map is definite with its keys in ascending order, so strict input gives canonical extras. The writer merges them among the declared members in key order (`field_order` `.encoded_key`); in the default write they follow the declared members. In JSON the object keeps the input order, and its members follow the declared ones; in a canonical write (see [Canonical JSON](#canonical-json-rfc-8785)) they are merged among the declared members in UTF-16 order, and the object must be canonical already, or `serializeCanonical` canonicalizes it. An extras entry that repeats a declared member is `error.DuplicateField` on write, so no output has a member twice. A CBOR extras key must be definite text with the shortest head (`error.UnexpectedType` for another kind, `error.NonDeterministicEncoding` for another spelling), and where the write merges the extras among the declared members, ascending. A `Raw` built by hand must have the form a read leaves: a definite CBOR map in key order, or a JSON object. The write checks the extras as it checks any `Raw` (see [Raw items](#raw-items)), in full before the first byte of the map.

### Pull reader

For a shape known only while reading, `cbor.pullReader(allocator, input, cfg)` and `json.pullReader(...)` return a reader. Its `next()` returns the events of one item in order, then null after the last. Events are `zerde.Event`: `null`, `bool`, `integer`, `float`, `text`, `bytes`, and the start and end of arrays and maps, with their counts when the format states them. A map's events are its keys and values alternately. `skip()` consumes the next value whole (at the end of a container it is `error.UnexpectedType`), `finish()` checks that the item is complete and nothing follows, and `deinit()` releases the reader.

A reader checks what a typed read checks and takes the same configuration: the mode, the limits, no repeated key in a CBOR map, and UTF-8. A CBOR map key must be a scalar. Text and byte strings borrow the input, which must outlive the reader, unless they were chunked or escaped. They stay valid until the next call.

`reader.raw()` returns the next item whole, as the bytes it was read from, where a value is expected. It is the item `readRaw` gives a `Raw` field, checked by the mode and limits. An end or a map key where a value is due is `error.UnexpectedType`. A decode hook uses it to keep the span it consumed.

### Value writer

`cbor.valueWriter(allocator, writer, cfg)` and `json.valueWriter(...)` write a value whose shape is known only while writing. Call `writeNull`, `writeBool`, `writeInt`, `writeFloat`, `writeText`, `writeBytes` or `writeRaw` for an item; `beginArray`/`endArray` and `beginMap`/`endMap` around a container; and `finish()` at the end. `writeEvent` takes a `zerde.Event`, so a pull reader can be copied into a writer. A map's items are keys and values alternately.

Maps are sorted when they close. CBOR with `.deterministic = true` orders keys by their encoded bytes (RFC 8949 §4.2.1; any item can be a key) and writes each float in its shortest exact width. JSON orders text keys shorter first, then bytewise (the same order); `.sort_keys = false` keeps insertion order; `.canonical = true` orders them by UTF-16 code unit (RFC 8785) whatever `sort_keys` says. A repeated key is `error.DuplicateField`, with `.sort_keys = false` too. A deterministic CBOR map also takes the float-zero keys that a strict read takes, and no others: 0.0 and -0.0 are one key, and an array or map key that holds a float zero is `error.NonDeterministicEncoding`. A `writeRaw` item nests inside the containers that are open, and at most 128 open in all. An unbalanced container is `error.UnbalancedContainers`. CBOR arrays and maps are buffered so their lengths are definite. JSON arrays are written as they come. JSON bytes follow the config's `bytes` encoding. A NaN or infinity is refused.

Containers are the only place a value writer buffers. `max_container_bytes` in the config bounds it (default unbounded; also a runtime field of the writer). It is the most output one open container may hold: a CBOR array or map, or a JSON map with the arrays inside it. A write or a close that would exceed it is `error.ContainerTooLarge`. The decision uses the size of the item before anything is allocated for it, so a megabyte of text written into a small container costs nothing. Sizes are counted a few bytes high per item (a CBOR head as nine bytes, a JSON separator), never low. Output outside every container goes straight to the writer and is not counted. The size of a string is computed only when a limit is set. A map's index of entries (24 bytes each, at most one per two bytes of the container) is added on top.

### Wire types with hooks

A type decides its own wire form with hooks, for a layout the typed walk cannot derive (a span, an optional that is an array of zero or one item, a union as `[tag, payload]`). Declare any of:

- `pub fn zerdeDecode(allocator: std.mem.Allocator, reader: anytype) anyerror!T`: reads exactly one item from a pull reader (`next`, `skip`; see [Pull reader](#pull-reader)) under the read's mode and limits. A hook that leaves part of its item unread is `error.HookIncomplete`.
- `pub fn zerdeEncode(self: T, encoder: anytype) anyerror!void`: writes one item through an `Encoder`: `writeNull`, `writeBool`, `writeInt`, `writeFloat`, `writeText`, `writeBytes`, `writeRaw`, and `beginArray(len)`/`endArray`, `beginMap(len)`/`endMap`. It streams, with no buffering and no allocation. The caller states each length up front and meets it exactly (a map takes twice as many items: key, value, ...). The caller also writes a map's entries in the order the output needs. In a write that is neither deterministic nor canonical a repeated key is written as given, and a read then refuses it. It keeps the guarantees of `cbor.valueWriter` that it can: a wrong count is `error.LengthMismatch`, nesting is at most 128 counted with the containers around the hook's item, text must be UTF-8, `writeRaw` takes one checked item, and the item must be complete when the hook returns. In a deterministic CBOR write, each key must sort after the previous one by its encoded bytes (`error.NonDeterministicEncoding`, `error.DuplicateField`). A key is a scalar or a `writeRaw` item of at most 1024 encoded bytes (`error.KeyTooLong`; `error.UnexpectedType` for an array or map). In a canonical JSON write it also checks numbers and `writeRaw` text, and the keys of a map must rise in UTF-16 order, with the same key bound; `serializeCanonical` gives the hook an encoder that sorts instead (see [Canonical JSON](#canonical-json-rfc-8785)).
- `pub fn zerdeFree(self: T, allocator: std.mem.Allocator) void`: what `zerde.free` calls to release what `zerdeDecode` allocated. Without it, the value is left alone.

The hooks work for any struct, union or enum, as a field, an element or an optional, in CBOR and JSON.

A hook reads numbers as the pull reader gives them: by token, as an `integer` or a `float` event. A JSON `2.0` is a float event whose text is gone, so a hook cannot apply the integer-field rule (a whole number in any spelling) by itself; `reader.readTyped(T, allocator, serde_cfg)` runs the typed read, which does.

### Reflection

`zerde.reflect` describes a schema type as the typed layer sees it, for generators (declarations, grammars, printers) that should not re-derive its rules. Everything is comptime and takes the `cfg` that a read or write takes (`.{}` for none), because call-site overrides and `rename_all` change the wire form:

- `kindOf(T)` is a `Kind`: `bool`, `int`, `float`, `text`, `byte_string`, `byte_array`, `raw`, `optional`, `array`, `list`, `pointer`, `enum`, `struct`, `packed`, `union`, `hook` or `none`. `packed` is a `packed struct`: one integer, of the type `backing(T)`, with no members (`fields` refuses it).
- `fields(T, cfg)` lists a struct's fields in declaration order. Each entry has the Zig `name`, the `wire` key (text or integer), the field `type` and its `kind`, its `bounds`, its `optional` policy, `nested_optional`, `has_default`, and whether it is the `extras` field. `defaultOf(T, name)` gives a default.
- `writeOrder(T, Format, cfg, format_cfg)` gives the indexes of the members a write emits, in order, for example `zerde.reflect.writeOrder(T, zerde.cbor, .{}, .{ .deterministic = true })`.
- `variants(T, cfg)` lists a union's variants with their `wire` key and payload type. For an untagged union that key, and the `wire` key `wire.describe` copies, name nothing on the wire; `unionRepr(T)` says which kind of union it is and `variantKinds(T, cfg)` gives the kinds each variant takes. `enumInfo(T, cfg)` gives an enum's values and how a write carries them. `intRange(T)` and `childOf(T)` are also available.

A description is shallow: a field carries its `type`, and a generator describes that type in turn, so recursive types need no special handling. `tests/typed_tests.zig` builds a small declaration generator from it.

### Bulk string scans

The JSON and CBOR backends find the end of a string, escape text and validate UTF-8 over runs of bytes (`zerde.bulk`). The scan for the end of a string uses vectors where the target has them (native, or WebAssembly with `simd128`) and 64-bit integer operations elsewhere, so a build without `simd128` still gains speed. Escaping works a run at a time, writes each escape into the writer's spare buffer when it fits, and writes exactly what `std.json.Stringify` writes. UTF-8 validation uses the standard library's validator where that validator skips ASCII in vector chunks (native, or WebAssembly with SIMD), and the word-at-a-time validator (`validUtf8Words`) elsewhere. `zig build bench-bulk -Doptimize=ReleaseFast` compares them; numbers are in [`bench/BULK.md`](bench/BULK.md).

### Names are matched, not allocated

A map key or string that is only compared with names a type declares (a union's variants, a struct's fields, an enum's names) is read without allocating, in CBOR and JSON. The format hands the typed layer the bytes: the input's own, or the chunks or unescaped characters joined in a stack buffer as long as the longest declared name. A key longer than every name is `.long`: it is read to its end and checked, and it matches no name. `readStringShort`, `nextObjectKeyShort` and, in JSON, `nextObjectFieldIndex` do this. A key that no field declares is allocated only for the repeated-key check of a CBOR read that accepts unknown members, and for `extras`. Under `deny_unknown_fields` without `extras`, such a key is refused as it is read and is not allocated.

The other formats do not allocate for a key or a name either. MessagePack, BSON, TOML, YAML and ZON hand the typed layer the input's own bytes for a key and for an enum's name. ZON decodes an enum's name written as a string literal with escapes into a stack buffer as long as the longest name (`readStringShort`) and checks a longer literal to its end. TOML and YAML build a document before the typed read. A key or string with escapes is decoded into that document, which is an allocation of the parse, not of the read.

### Raw items

A field of type `cbor.Raw` or `json.Raw` is one item of that format, checked and kept as its own bytes instead of decoded. Each is a `struct { bytes: []const u8 }` that carries its format in its type. The item is a CBOR item, or the text of a JSON value without the whitespace around it. The read checks it as the mode and limits say: a strict read refuses a non-deterministic item inside it, and a lenient read takes any well-formed one (CBOR tags included). A `cbor.Raw` cannot be written as JSON, nor a `json.Raw` as CBOR; this does not compile. A `Raw` is copied, or borrowed from the input in an aliased parse, like a `ByteString`.

A write checks a `Raw` again, whatever made it, and refuses what would not read back: malformed CBOR or JSON, text that is not UTF-8, and nesting beyond 128 (`error.InvalidUtf8`, `error.CborNestingTooDeep`, `error.JsonNestingTooDeep`, `error.TrailingCharacters`, and the parse errors). The 128 count the containers around the `Raw` too, and a typed write does not open a 129th container of its own either, whether the type or an encode hook asks for it. A read with a smaller `max_depth` can still refuse what was written. A deterministic CBOR write also refuses a `Raw` that is not itself deterministic, with `error.NonDeterministicEncoding` (or `error.UnexpectedTag`). It promises that equal values give equal bytes, and it cannot keep that promise for bytes it must put out as they are. The write has no allocator, so it does not rewrite them. A canonical JSON write is the same: it refuses a `json.Raw` that is not canonical (`error.NonCanonicalJson`), and `json.serializeCanonical` canonicalizes it.

`zerde.cbor.canonicalize(allocator, bytes)` returns the deterministic form of an item: shortest heads, definite lengths, joined strings, the shortest exact float, and maps in key order. A tag, a repeated key, or an array or map key that holds a float zero is an error, so a strict read accepts the result. Pass the `Raw` or extras field of a lenient read through it before a deterministic write. A non-deterministic write puts a well-formed `Raw` back as it is. `zerde.cbor.validate(allocator, bytes)` checks that one item is well-formed with no repeated key. Checks that need no allocation do not look for a repeated key outside a deterministic write.

`zerde.cbor.canonicalizeInto(dst, scratch, bytes)` is the same without an allocator. It writes the deterministic form to the front of `dst` and returns it. The form is never longer than `bytes`, so a `dst` of that length is enough; otherwise the error is `error.NoSpaceLeft`. It puts a map in key order through an index of its entries in `scratch`, 8 bytes an entry. Each entry is then written once, from the input, in order. There is no working buffer and no copy of the result. `zerde.cbor.canonicalScratchSize(n)` is the scratch for `n` map entries open at once (a map's own and those of the maps that hold it; `error.OutOfMemory` when short).

`canonicalizeInto` differs from `canonicalize` in one way, so the two accept different inputs. `canonicalize` takes a map key that is an array or a map. `canonicalizeInto` refuses it with `error.UnexpectedType`, as the pull reader does, because ordering it would need its own canonical form kept, which has no bound. Repeated keys (any spelling, and 0.0 with -0.0) are `error.DuplicateField`.

JSON writes a float as the shortest digits that read back to the same value, laid out as ECMAScript's Number::toString does (RFC 8785). The form is decimal from 1e-6 up to 1e21 (a whole number has no point: `100`), and scientific with a signed exponent otherwise (`1e+21`, `1.2345e-7`). So `JSON.stringify` writes the same bytes. Negative zero is the one difference: it is written `-0` so that it reads back as itself. The float payload of an untagged union is the exception: its whole numbers get `.0` (`2.0`, `-0.0`) so that they read back as floats; see [Untagged unions](#untagged-unions). No float is longer than 25 bytes (`f64`) or 41 (`f128`).

### Canonical JSON (RFC 8785)

`WriteConfig.canonical` writes the one JSON form of a value that RFC 8785 (JCS) defines, so that a hash or a signature over it is stable. There are three ways in:

- A typed or `zerde.value` write from Zig data: `zerde.json.serializeWith(&writer, value, .{}, .{ .canonical = true })` streams and takes no allocator; `zerde.json.serializeCanonical(allocator, &writer, value, serde_cfg, format_cfg)` has one; `zerde.value.serializeJsonCanonical(allocator, &writer, value)` writes a `Value`; `json.valueWriter` with `.canonical = true` is the writer for a shape known at run time.
- `zerde.json.canonicalize(allocator, bytes)` (and `canonicalizeWith`, which takes the read limits) turns JSON text into its canonical form.
- `zerde.json.verifyCanonical(bytes)` and `isCanonical(bytes)` check that text is canonical already. They allocate nothing and keep a stack of 128 levels, so a host with no heap can run them, such as a Durable Object that only verifies what a Worker canonicalized. They accept exactly what a canonical write and `canonicalize` put out. A text that is not JSON gets the reader's errors, JSON that is not canonical is `error.NonCanonicalJson`, and a repeated key is `error.DuplicateField`.

The rules:

- No whitespace. Strings are written with the escapes `\"`, `\\`, `\b \f \n \r \t` and lowercase `\u00xx` for other bytes below 0x20, and all else as UTF-8; invalid UTF-8 is `error.InvalidUtf8`.
- Keys sort by UTF-16 code unit at every level (`meta` order `utf16`). It differs from byte order only above U+E000: U+1F600 sorts before U+FB33. A canonical write sorts a struct's fields at compile time; a `SortedMap` is stored in length-first order, so only `serializeCanonical` writes one (a compile error otherwise). A repeated key is `error.DuplicateField`.
- Numbers are written as ECMAScript `Number::toString` writes the `f64`: `1e+21`, `1e-7`, `4.5`, and a zero as `0` (a canonical write does not keep the sign of `-0.0`). A number keeps its exact value or is refused with `error.InexactNumber`; no path rounds. A float is exact when `f64` holds it: an `f32` or `f16` always, an `f80` or `f128` only if its text reads back as the same value in that type. An integer is written only when an `f64` holds it exactly and its canonical text names the same integer: up to 2^53 its digits, above it the text of the `f64` (2^54 is `18014398509481984`, 10^21 is `1e+21`), while 2^53 + 1, 2^60 and 10^30 are `error.InexactNumber`. A number in input text (`canonicalize`) is kept when its canonical text has the same decimal value: `1.0`, `1e2`, `0.1` and `295147905179352830000` pass; `9007199254740993`, `1152921504606846976`, `333333333.33333329` and `1e400` are refused. RFC 8785 rounds such input to the nearest `f64` instead, and I-JSON (RFC 7493 §2.2) asks that a message hold no number with more precision than an `f64`. To carry a large integer exactly, send it as a string (`plans/api.md` (a)).
- The float of an untagged union is written with no `.0`, so a canonical `2` reads back as the integer variant.

A write with `.canonical = true` streams, so it refuses what needs memory or is not canonical already: a `Raw` item, an extras object and an encode hook's `writeRaw` text must be canonical (`error.NonCanonicalJson`), and an encode hook's keys must come in strictly rising order (`error.NonCanonicalJson`, `error.DuplicateField`; the encoder keeps the key before, and the keys of all open maps share 1024 bytes, `error.KeyTooLong`). `serializeCanonical` has the allocator to canonicalize them and to sort a `SortedMap` and a hook's keys instead. `resumable.Render` with `canonical` is a compile error: read the CBOR with `cbor.pullReader` into `json.valueWriter` with `.canonical = true`.

### Resumable writes

`zerde.resumable.Writer(Format, T, serde_cfg, format_cfg)` writes a `T` as JSON or CBOR in fixed windows. `init()` makes the cursor: a few words per open container, about 1 KB, owned by the caller. `fill(value, window)` writes the next piece into `window` and returns `.{ .len, .done }`. A stream can thus be fed a value of any size from one window of, say, 64 KiB, a window at a time as the consumer has room.

Nothing is buffered, sorted or written twice. A window ends at a token or inside a long string, byte string or `Raw`, which continues from its byte. The next call goes down the same path of containers by the indexes the cursor keeps. It is the typed walk of `serializeWith`, so the bytes are the same and every rule of the schema holds.

A window must hold one token. `Writer.min_window` is the minimum: 64 bytes for a number or head (which holds any float of either format), plus the longest field name in escaped form, plus 7. A smaller window is `error.WindowTooSmall`. Not supported (compile errors): extras, encode hooks and `bin`'s sequence path. The value must be the same in every call. `zig build bench-wire` measures the windows against the whole write on real text (`bench/WIRE.md`).

`zerde.resumable.Render(json_cfg)` renders stored CBOR as JSON in windows. `fill(stored, window)` writes the bytes that result from reading the item with `cbor.pullReader` (strict) into `json.valueWriter`. Nothing is buffered or sorted: a deterministic item's keys are stored in the order the value writer sorts them into. A long string or byte string goes through the window a piece at a time. The first window decides everything that can fail for the whole item, so no window is written for an item that cannot be rendered. The item must be strict CBOR (`cbor.verifyStrict`), every map key must be text (`error.UnexpectedType`), every float must be finite (`error.NonFiniteFloat`), and, with bytes written as JSON strings (the default), every byte string must be UTF-8 (`error.InvalidUtf8`). Its state is a word or two for each open container, about 3.4 KB. A window needs `Render.min_window` (64) bytes. `zig build bench-wire` measures it against the whole render. Render knows no types, so it writes a float `2.0` as `2`, and an untagged union that reads its output gets the integer variant; read the stored CBOR with a typed untagged union, or use a union with a float variant and no integer variant, to keep the kind.

### Resumable reads

`zerde.resumable.Decoder(T, serde_cfg, cbor_cfg).init(.{}, allocator)` reads a `T` from strict CBOR that arrives in pieces, as a request body does. `feed(chunk)` takes a whole chunk and returns whether the value is complete (`true`) or more is due (`false`). `finish()` gives the value, or `error.UnexpectedEndOfInput` if the input ended first. The chunks may be cut anywhere, including inside a head or a string, and a one-byte chunk works as well as a large one. For every way the input is cut, the value or the error is that of the whole-input strict read (`mode = .strict`, which `cbor_cfg` must set), except in the deliberate differences listed below. Bytes after the value are `error.TrailingCharacters`, and an error repeats on every later call. `zerde.chunk.Reader(Config)` is the reader under it. It keeps no input, only a head cut by the end of a chunk (8 bytes), the limits and three counters.

The config bounds what the decoder keeps. The typed walk is the one of `parseSlice`: the same functions apply every rule of the schema, bound, optional policy and key. It writes into a destination (`typed.deserializeValue` takes a `*Of(T)`), so what a container has read so far is in the value, and a frame of the cursor keeps where it is: a few words per open container, optional or pointer. The cursor is sized at compile time from `max_depth` and from the type (`resumable.zig`). `max_input_bytes` and `max_items` bound the whole stream however it is cut. Each call goes down the same path of containers again, and each level continues from where it was, as in the resumable write. An untagged union takes a frame of its own but opens no container, so it adds no level of `max_depth`.

A resumable read differs from a whole read in these deliberate ways:

- **Every string, byte string and `Raw` is copied** once, into an allocation of exactly its length (a `Raw` grows as it arrives, within its bound, and is cut to its length), since the chunk is gone when the read continues. A length is checked against `max_len`, `max_string_len` and what the stream may still hold before anything is allocated for it. A `Raw` is bounded as a string is: by its `max_len` and by `max_string_len`. Nothing is freed on an error, so the allocator must be an arena or a fixed buffer.
- **A struct is read as a merge over its fields in the order of their encoded keys**, with no flag for a field, whatever order it is declared in. A key that does not rise is `error.DuplicateField` or `error.NonDeterministicEncoding`. A required field with no key is `error.MissingField`, reported after the last key. A struct must `deny_unknown_fields` and have no extras (a key no field declares is `error.UnknownField`). A struct key that is neither text nor an integer is refused where it is met, without being read to its end. This is the one case in which the whole read may report an error in such a key before it reports the unknown one: a key that is malformed, and a key that a profile option (`allowed_key_kinds`, `allowed_simple_values`) refuses, for the simple value it is or for a key inside it, such as `false` under `allowed_simple_values = &.{.null_value}` or the integer key inside a map key. The resumable read reports `error.UnknownField` for it.
- **A `Raw` item with two faults** may report a different one. The resumable read checks a `Raw` item's heads, lengths and limits as they arrive, and its key order, repeated keys, float-zero keys and UTF-8 once the item is whole. So where the whole read reports a key-order, repeated-key, float-zero-key or UTF-8 error that comes first in the input, the resumable read may report a head, length, limit or profile-option error that comes later. Both refuse the same inputs.
- **A union** may report a different error in two cases. A tag before a union is `error.UnexpectedTag` in one read and `error.UnexpectedType` in the other. A second entry in a union's map is `error.LengthMismatch` in one and `error.DuplicateField` in the other.
- **An array head that claims more items than the input holds** is `error.UnexpectedEndOfInput` at once in the whole read. The resumable read knows only `max_input_bytes`, so it reads on and reports the fault it meets first.
- A decode hook is a compile error, and so is `max_depth` above 128.

`wire.Resumable(T, serde_cfg, cbor_cfg)` is the same read into `wire.Wire(T)` in a caller region. `init(&self, output, base)` sets it up in place (it points into itself). `feed` and `finish` work as above; `finish` gives the value and the bytes of `output` it used. `wire.resumableRegionSizes(T, serde_cfg, cbor_cfg)` (and `maxResumableArenaSize`) gives its bound at compile time, as `regionSizes` does for `decodeInto`. It charges the strings and `Raw` items, since they are copied (a whole-input strict read charges none). A region of exactly that size holds any input the config allows, and `scratch` is empty (a `Raw` validator's block comes off the end of `output` for the length of the call, and `.output` counts it). Every string needs a bound (`max_len` or `max_string_len`), and a `SortedMap`'s keys need `max_string_len`.

`wire.StreamResumable(T, serde_cfg, cbor_cfg)` leaves the text and the byte strings in the stream. Use it for a frame the caller keeps whole (in JavaScript, the frame itself) and a decode that must not copy its payload in. The span of a text or a byte string is `{ offset, len }`, where `offset` is the position of its first byte from the stream's first byte (`error.OffsetOutOfRange` past 4 GiB). A text is checked as UTF-8 a piece at a time as it passes, a byte string is only counted, and `len` is held to `max_len` from the head. A declared default is not in the stream, so a type whose defaults hold a text or byte string that is not empty (other than a sorted map's key) is a compile error.

What is still copied into `output` is what must be compared or checked whole: the arrays, a `Raw` and a `SortedMap`'s keys. Their span is an offset from `base` into `output`, so the type of a field tells which of the two a span names. `wire.streamRegionSizes` (and `maxStreamArenaSize`) gives the bound: the arrays, the `Raw` items and the keys, and no string. A type of text and byte strings alone is thus bounded by its arrays, however long its strings are. A `Raw` buffer never grows past what `max_input_bytes` still allows, so the bound holds when that limit is the smaller one. `bench-wire` measures both decodes.

### Sorted maps

`zerde.SortedMap(V)` is a map whose keys are data (labels, history, limits). It is a slice of `Entry { key, value }` sorted by encoded text key (shorter first, then bytewise). `get`, `getPtr` and `index` find an entry by binary search, with no hash table and no copy of a key. An aliased read keeps the input's bytes. In a decode into `wire.Wire`, it is `{ entries: Span }` over `{ key: Span, value: Wire(V) }`. CBOR and JSON read and write it as a map of text keys.

Every read refuses a repeated key (`error.DuplicateField`). A strict CBOR read also refuses a key that does not sort after the one before it (`error.NonDeterministicEncoding`). Any other read (lenient CBOR, JSON) accepts the keys in any order and sorts the entries, so the value is always sorted and binary search holds. A write refuses entries out of order (the same errors). A field's `max_len` bounds the entries (checked from the map's head when its length is stated, and at each entry otherwise), and `.elem` bounds each value. A resumable write of one goes entry by entry. A key longer than the window goes through it a piece at a time, and a key follows `trusted_text` as any text does. The write refuses an entry out of order when it reaches it.

### Gather encode

`zerde.gather.encode(T, skeleton, refs, base, min_len, value, serde_cfg, cbor_cfg)` writes a CBOR frame without copying its large byte strings. Everything else (heads, keys, small values) goes into the caller's `skeleton`. For each `ByteString` or `Raw` of at least `min_len` bytes, it writes the head, leaves the bytes out, and records a `gather.Ref` `{ skeleton_offset, offset, len }` in `refs`. The bytes are at `offset` from `base` (an address as in `wire.Span`) and go at `skeleton_offset`. A host that owns the buffer enqueues the pieces itself, so the payload never enters the region the skeleton is in. `gather.assemble(dst, gathered, memory)` builds the whole frame, which is the bytes `serializeWith` writes. Both regions are the caller's (`error.NoSpaceLeft` when short). A byte below `base` or beyond `u32` is `error.OffsetOutOfRange`. A `[N]u8` field is copied into the skeleton, since the walk holds only a copy of it.

### Fixed-layout wire types

`zerde.wire` generates, from a schema type, the same value laid out as C lays out a struct, for code that reads it by offset out of linear memory (TypeScript over WebAssembly, say) with no parser:

- `wire.Wire(T)` is the type. Integers are u8, u16, u32, u64 or the signed kinds (`usize`, `isize`, C types and other widths are a compile error, so the layout is the same on every target). Floats are f32 or f64. A bool is a `u8` that must be 0 or 1 (`error.InvalidTag` otherwise). An enum is the smallest 8-, 16-, 32- or 64-bit integer that holds its values (signed if one is negative). `[N]T` is `[N]Wire(T)`. Text, a `ByteString`, a `Raw` and any slice are a `wire.Span` (`extern struct { offset: u32, len: u32 }`); `len` counts bytes, or elements for a slice, which is a contiguous `Wire(element)` array. `?T` is `wire.Opt(Wire(T))` (a presence byte, 0 or 1, then the value, zero when absent). A `packed struct` is its backing integer, widened to the smallest of 8, 16, 32 and 64 bits that holds it, with its signedness (see [Packed structs](#packed-structs)). A struct is an `extern struct` of its members in declaration order. A slice whose element has size 0 (a struct without fields, `[0]T`, a struct of only those) is a compile error, since its span would name no memory and lose the count. A tagged union is `extern struct { tag: u8, payload: extern union { ... } }`: the tag is the variant's index in declaration order, and a variant without payload has no member in the union.
- `wire.decode(Format, T, arena, base, input, serde_cfg, format_cfg)` reads one `T` from `input` (CBOR or JSON) and returns its `Wire(T)`. The read is the typed read, aliased, with every rule of `T` and of the config (strict mode, limits, bounds, validators, integer keys, optional policies). It is the typed walk with a sink that builds `Wire(T)` as it reads, so there is no second set of rules to drift. A struct's own `check` is called on the typed struct, which is rebuilt for the call in arena space that is handed back at once. `arena` must be a `*std.heap.FixedBufferAllocator`: nothing is freed, and on an error it is put back as it was. Spans are offsets from `base`: 0 on wasm32, where an offset is a linear-memory address, or the address of a region that holds both the input and the arena on a native target. An offset or an end beyond `u32`, or an address before `base`, is `error.OffsetOutOfRange`.
- Where the bytes are: a plain text or byte string and a `Raw` stay in `input`, which must stay in place while the wire value is read. These are written into the arena, once, as the wire array: a JSON string with an escape, a chunked CBOR string, bytes that JSON decodes from base64, and every array of structs, unions, optionals, enums, bools or arrays. There is no typed array before it: the read builds the wire layout directly. A list of integers and floats is the same array of its own elements. A declared default is in static memory, so for a field the input does not name, the read copies the default's text, byte strings, `Raw` items and lists into the arena. So a span points into the input or the arena, and both must be in memory that `base` reaches. The read zeroes the padding and the unused union bytes of the items its spans name, so they keep nothing the arena held before; the bytes of the arena that no span names are not all written.
- `wire.maxArenaSize(Format, T, serde_cfg, format_cfg)` is an upper bound, computed at comptime, of the bytes a decode takes from the arena. It uses the `max_len` and `.elem` of each field and these `format_cfg` settings:
  - `max_items`: items in the whole input. It bounds every list without a `max_len` and all lists together, so nesting such lists does not multiply the bound.
  - `max_string_len` and `max_depth`.
  - `max_input_bytes`, which `decode` enforces (`error.InputTooLarge`).
  - `mode`: a strict CBOR read has only definite strings and lengths, so it rewrites no string and allocates each list once, at its exact size. `mode` is a CBOR setting and a compile error for another `Format`.

  The bound also counts the copies of the declared defaults, at their exact sizes, for each struct that can take them (per item of `max_items` in a list without a `max_len`).

  A struct with a `check` is checked on a typed copy of itself: the sink rebuilds it from the wire layout in the output, once the read has filled the output for that subtree, runs `check` and gives the rebuild back. The rebuild holds at most 128 open containers, so a decode whose declared defaults nest the checked value deeper is `error.WireNestingTooDeep`. The rebuild allocates the typed element of each list of non-scalar elements, which can be twice the wire element (text, bytes, a `Raw` and a list of scalars alias and cost nothing; a list of packed structs is not a scalar list). The bound adds the largest such rebuild over every struct with a `check` (`.output` of `regionSizes`, `resumableRegionSizes` and `streamRegionSizes`; 0 for a type with no `check`). In a `StreamResumable` read (the type itself, and `streamRegionSizes`) a text or byte string stays in the stream, which the check could not see, so a struct with a `check` that holds one (other than a sorted map's key) is a compile error; a `Raw` and a sorted map's keys are in the output, and the check reads them.

  A key is never allocated (see [Names are matched, not allocated](#names-are-matched-not-allocated)), so the bound has no term for the keys of unions or structs. A pointer has no wire layout (use a slice or an optional). A type that recurses through a list is charged down to `max_depth`. The bound is computed in 64 bits and is a compile error only when it does not fit the target's `usize`. A bound set on a union variant (`serde.fields.<variant>`) applies to its payload, in the read and in the bound. An untagged union adds no depth level to the bound, since it opens no container; a tagged union adds one.

  Only what is rewritten costs. A rewritten string (a JSON string with an escape, a chunked CBOR string, bytes decoded from base64) is measured first and written once, so it costs its length and nothing while it is built, and the strings together hold at most the input. A list costs the capacities an array list grows through. A `Raw` item costs only what the CBOR reader keeps to check its map keys (once, reused from one item to the next). It is a compile error when something a decode reaches has no bound, when a struct accepts unknown members (set `deny_unknown_fields`), or when a struct collects extras.

  The bound is not tight, but is within a small factor of the worst input. Tests decode adversarial requests (escaped and chunked strings, base64 payloads, a chain of maps used as keys) into an arena of exactly the bound, and the bound is between one and four times what they use. Without `max_input_bytes`, the text bound is the sum of the fields' own `max_len`, which is large when `max_len` is large.
- `wire.decodeInto(Format, T, output, scratch, base, input, serde_cfg, format_cfg)` is `decode` with no allocator in the API. `output` and `scratch` are byte slices. It returns `Decoded(T)`: the value and `used`, the bytes of `output` that hold what it points at. `wire.regionSizes(Format, T, serde_cfg, format_cfg)` gives their sizes at compile time. `.output` is for what the wire value points at outside the input, which stays: the arrays, the rewritten strings and the copies of declared defaults. `.scratch` is for what the reader keeps while it reads: the key records of a lenient CBOR read of a `Raw`, and the name spans of a JSON `Raw`. The block a `Raw` validator runs on (`validate_bytes`) is in it too, and the strings a `json.Raw` decodes while it is checked (an escaped string or member name). A strict CBOR read, or a JSON read without a `Raw` and without a validator, needs none. Together they are `maxArenaSize`, and each is an upper bound of its own. The scratch is free again when the call returns, so one region serves every decode and the output region stays as small as the value. A region too small is `error.OutOfMemory`. A resumable decode into a region (`wire.Resumable`, see [Resumable reads](#resumable-reads)) has its own `wire.resumableRegionSizes`.
- `wire.encode(Format, T, arena, memory, wire, writer, serde_cfg, format_cfg, read_cfg)` writes a wire value as the typed value would be written (same order, keys, optional policy, determinism). It rebuilds the typed value first, in `arena` (put back afterward), because the writers stream and keep no memory of their own. The rebuild holds to the limits of `read_cfg`, the read config that a decode of the same type uses (`wire.Limited(Format, serde_cfg, read_cfg)`), because a wire value that the caller built is bound by no limit and spans may alias or name their own container: a list longer than the `max_len` of its field or element is `error.LengthOutOfBounds`, more than `max_items` rebuilt elements (counted as rebuilt, so aliasing is bounded) is `error.TooManyItems`, and containers nested deeper than `max_depth` (128 by default) are the format's own error (`error.CborNestingTooDeep`, `error.JsonNestingTooDeep`). `wire.encodeArenaSize(Format, T, serde_cfg, read_cfg)` is then the size of `arena` that is enough for any wire value `encode` accepts. Every list that is not a list of scalars needs a bound for it, a field's `max_len` or `max_items` in `read_cfg`, and a list with neither is a compile error from `encode` and from `encodeArenaSize`. A read does not hold a declared default to these limits, and `encode` does: a value that a decode returned is refused when a default in it is longer than its field's `max_len` (`error.LengthOutOfBounds`) or takes the rebuilt elements past `max_items` (`error.TooManyItems`). For such a type, pass `encode` a `read_cfg` whose `max_items` counts the defaults, and give the field a `max_len` that its default fits. These limits bound the arena; they do not make the output readable under `read_cfg`: `min_len`, `min`, `max`, a struct's `check` and a `Raw` validator are not applied, and the write config and the read config can disagree, for example on determinism. A wire value that came from outside is not trusted. `memory` is a `wire.Memory`: the base and the ranges a span may point into (the input and the arena). A span outside them, misaligned for what it holds, or whose sum overflows is `error.OffsetOutOfRange`. An enum value, tag or presence byte that means nothing is `error.InvalidTag`. `wire.toWire` and `wire.fromWire(T, limited, allocator, memory, wire)` are the conversions; `limited` is `null`, or `wire.Limited(...)` to hold the rebuild to a read's limits as `encode` does. With `null`, more than 128 open containers are `error.WireNestingTooDeep`, and spans may alias, so only the allocator bounds what the rebuild takes. `wire.spanOf` and `Memory.bytesOf` convert a span.
- `wire.describe(T, cfg)` returns the layout as a comptime tree (`Node`: kind, size, alignment, and for each member its name, wire key and `@offsetOf` offset), so a generator of accessors for another language needs no layout rule of its own.
- `wire.Hooked(T)` (and `wire.HookedWith(T, serde_cfg)`, which gives the inner type a call site's config) is a struct field type for a wire value inside a larger typed message. Its decode hook reads a `T` with `reader.readTyped(T, allocator, serde_cfg)` and converts it. It takes the base from `reader.userData()`, the word a caller sets on a deserializer it builds itself (`d.user_data = base`; `zerde.typed.deserialize` reads through it). The default is 0, which is right on wasm32. Like `decode`, it needs a fixed-buffer allocator. It has no encode hook, because an encode hook streams and has no allocator to rebuild the typed value in. Write a wire value with `wire.encode`.

A type with no wire layout (a hook type, a tuple, a union without a tag type, a nested optional) is a compile error.

### Reader modes and limits

CBOR `ReadConfig.mode` is `.lenient` (the default; everything described above) or `.strict`. A strict read accepts only the deterministic encoding of RFC 8949 §4.2.1 with the preferred floats of §4.2.2, which is what `WriteConfig.deterministic` writes. Use it as the check at a boundary that requires canonical input. It requires shortest heads, definite lengths only, map keys in strictly ascending order of their encoded bytes, floats in the shortest exact width, NaN only as `0xf97e00`, and no tags (self-described CBOR included). Anything else is `error.NonDeterministicEncoding`, `error.DuplicateField` for a repeated key, or `error.UnexpectedTag` for a tag. Strict checks apply to skipped values and keys too. JSON has no mode, but `json.verifyCanonical(bytes)` is the check at a boundary that requires canonical JSON (RFC 8785): it allocates nothing (see [Canonical JSON](#canonical-json-rfc-8785)).

A strict read finds a repeated key as its neighbour and keeps no record and no sort for it. One data item has one deterministic encoding, so equal keys are adjacent in the ascending order and are compared as bytes. The bound of a `Raw` item has no key scratch. One pair of different encodings is one key: 0.0 and -0.0 (RFC 8949 §5.6.1). A map with both is `error.DuplicateField` (checked with two flags per map). A key that is an array or a map and holds a float zero anywhere inside it is `error.NonDeterministicEncoding`. This is the one input that a strict read refuses although it is well-formed and valid, because telling its repeats needs a record. A deterministic write applies the same rule to the `Raw` and extras values it puts out, and to the keys of its value writer and hook encoder.

Both readers take limits, so a hostile input costs a bounded amount: `max_depth` (open containers; at most 128, a larger value is a compile error), `max_items` (data items in the whole input, keys and values each counted, `error.TooManyItems`) and `max_string_len` (bytes of one string after decoding, `error.StringTooLong`). `max_input_bytes` sets the input size for a reader; a slice is already in memory and is not measured.

NaN and the infinities are values in CBOR (RFC 8949 §3.3). They are read into float fields and written. JSON has none (RFC 8259 §6), so the JSON writer refuses them (`error.NonFiniteFloat`). A profile that forbids them in CBOR sets `ReadConfig.refuse_non_finite`. Any NaN or infinity, in a field, a skipped value or a key, is then `error.NonFiniteFloat`.

Negative zero is a value distinct from 0.0 in CBOR (RFC 8949 §4.2.2 writes it `0xf98000`, and a strict read takes it), so by default it is read and written as it is. A profile that keeps no negative zero sets two options, both off by default:

- `ReadConfig.refuse_negative_zero` refuses -0.0 in any float width: in a field, a skipped value, a key, a `Raw` item, a `cbor.PullReader` and the resumable reads (`error.NegativeZero`).
- `WriteConfig.normalize_negative_zero` writes any float zero as +0 (`0xf90000` when deterministic), in the typed write, the value writer, the hook encoder and a resumable write, with or without `deterministic`.

A `Raw` or extras item copied as it is cannot be rewritten. A typed or hook write that normalizes therefore refuses one that holds -0.0 with `error.NegativeZero`. `ValueWriter.writeRaw` rewrites it when the writer is deterministic and refuses it otherwise. `cbor.canonicalizeWith(allocator, bytes, cfg)` and `cbor.canonicalizeIntoWith(dst, scratch, bytes, cfg)` (`canonicalize` and `canonicalizeInto` with the write options in `cfg`) write it as +0 and order float keys as written. A lenient read that does not refuse, followed by a write or a canonicalization that normalizes, stores -0 from JSON text and from any CBOR width as the same bytes. A strict read that refuses -0.0 reads those bytes back. JSON text output of -0 is unchanged (`-0`).

A profile that limits the data model sets three more options. Each is a list of what a read accepts, `null` (the default) restricts nothing, and anything not in a list is refused:

- `ReadConfig.allowed_tags: ?[]const u64`: the tag numbers that may appear. Any other tag is `error.UnexpectedTag`. `&.{}` refuses every tag, 55799 included.
- `ReadConfig.allowed_key_kinds: ?[]const cbor.MapKeyKind`: the kinds of map key that may appear, from `.unsigned`, `.negative`, `.bytes`, `.text`, `.array`, `.map`, `.tagged`, `.simple` and `.float`. A key of another kind is `error.UnexpectedType`.
- `ReadConfig.allowed_simple_values: ?[]const cbor.SimpleKind`: the simple values that may appear, from `.boolean`, `.null_value`, `.undefined_value` and `.unassigned` (the values 0-19 and 32-255). A float is not a simple value, and these options never refuse one. Any other simple value is `error.UnexpectedToken`.

```zig
// No tags; integer and text keys; only booleans and null.
const profile: zerde.cbor.ReadConfig = .{
    .allowed_tags = &.{},
    .allowed_key_kinds = &.{ .unsigned, .negative, .text },
    .allowed_simple_values = &.{ .boolean, .null_value },
};
```

The options follow these rules:

- **They only narrow.** Each refuses input that the position accepts by default, and none makes a position accept more. A typed field refuses every tag except 55799 in lenient mode, so `allowed_tags = &.{1}` admits tag 1 only in a `Raw` item, a skipped value, or a key that is skipped (an unknown key of a struct, a key of a skipped map). A typed field, and a union or `SortedMap` key, still refuse it. A strict read refuses every tag whatever the list says. A lenient read without `allowed_tags` still reads through tag 55799 and drops it.
- **They apply in every position:** a typed field, a skipped value, a map key (of a struct, a union, a `SortedMap`, a dynamic `Value` and a skipped map alike), a `Raw` item, a `cbor.PullReader` and the resumable reads, in both modes.
- **They apply to the input, whatever the schema.** With `allowed_key_kinds = &.{.text}`, an integer key is refused even where it matches a declared integer field.
- **Tag 55799 on a key** is checked as a tag first, so with no tags allowed `d9d9f7 6161` as a key is `error.UnexpectedTag`. Without a tag restriction, a key's kind is the kind of the item after any 55799 tags, so that key is a text key. A key that carries any other tag is `.tagged`.

The options control only which tags, key kinds and simple values may appear. They do not check a tag's content, byte strings as values, text normalization (NFC) or float width, so a profile with such rules, such as DAG-CBOR or dCBOR, is not fully expressible with them. To check a stored item against the profile outside a typed read, read it as `cbor.Raw` with the same config. A rule across fields is the struct's `check` hook.

`trusted_text = true` (a `ReadConfig` field of CBOR and JSON) skips the UTF-8 check of text and keys. Use it for an item that has been checked once already, such as plaintext this library wrote and a store authenticated. Everything else is still checked: escapes, control characters, the mode and the limits. `WriteConfig.trusted_text` skips the check a writer makes of text on the way out (`error.InvalidUtf8`) for typed strings, the value writers and the hook encoders, so a render of text read under a trusted read does not check it twice. With either set, bytes that are not UTF-8 pass as text, so never set one for input that has not been checked: the output of a write that skipped the check may not read back. A `Raw` is still checked in full when it is written. `bench/BULK.md` measures it: the option saves the check, which is small natively, and does not save the escape scan.
