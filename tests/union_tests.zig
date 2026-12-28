//! Tagged and untagged unions in every format, with what other encoders write for them. Each fixture is the output of a real
//! encoder; the comment above it names the encoder, its version and the call.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

const Point = struct { x: i32, y: i32 };
const Color = enum { red, green };
const Inner = union(enum) { unit, byte: u8 };

/// One variant with each kind of payload.
const Payload = union(enum) {
    unit,
    flag: bool,
    int: i32,
    float: f64,
    text: []const u8,
    fixed: [2]u8,
    blob: zerde.ByteString,
    list: []const u16,
    point: Point,
    maybe: ?u8,
    color: Color,
    nested: Inner,

    pub const serde = .{ .bytes = .string };
};

const payloads = [_]Payload{
    .unit,
    .{ .flag = true },
    .{ .int = -7 },
    .{ .float = 2.0 },
    .{ .text = "a" },
    .{ .fixed = .{ 0, 127 } },
    .{ .blob = .{ .bytes = "hi" } },
    .{ .list = &.{ 1, 300 } },
    .{ .list = &.{} },
    .{ .point = .{ .x = 1, .y = -2 } },
    .{ .maybe = 3 },
    .{ .color = .green },
    .{ .nested = .unit },
    .{ .nested = .{ .byte = 9 } },
};

const Holder = struct { one: Payload, many: []const Payload };

fn written(comptime Format: type, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serialize(Format, &out.writer, value);
    return out.toOwnedSlice();
}

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSlice(Format, T, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.parseSlice(Format, T, allocator, input));
}

fn expectRoundtrip(comptime Format: type, comptime T: type, value: T) !void {
    const bytes = try written(Format, value);
    defer allocator.free(bytes);
    try expectRead(Format, T, value, bytes);
}

const all_formats = .{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml, zerde.zon, zerde.bin };

test "a union with each kind of payload goes through every format and back, as a member and as an item" {
    inline for (all_formats) |Format| {
        try expectRoundtrip(Format, Holder, .{ .one = .{ .point = .{ .x = 3, .y = 4 } }, .many = &payloads });
        for (payloads) |one| try expectRoundtrip(Format, Holder, .{ .one = one, .many = &.{one} });
    }
}

test "a union at the root: a document with one member, where the format has a document" {
    inline for (all_formats) |Format| {
        for (payloads) |one| {
            // TOML and BSON have a table at the root, which the bare name of a variant without a payload is not.
            if (one == .unit and (Format == zerde.toml or Format == zerde.bson)) continue;
            try expectRoundtrip(Format, Payload, one);
        }
    }
    try std.testing.expectError(error.TomlInvalidTopLevelType, written(zerde.toml, Payload{ .unit = {} }));
    try std.testing.expectError(error.BsonRootMustBeDocument, written(zerde.bson, Payload{ .unit = {} }));
}

const RootKind = union(enum) {
    nothing: void,
    number: u8,
    text: []const u8,
    point: struct { x: u8 },
    points: []const struct { x: u8 },
    pub const serde = .{ .union_repr = .untagged };
};

test "a root whose value decides is refused when it is written and is no table" {
    for ([_]RootKind{ .{ .number = 1 }, .{ .text = "a" }, .{ .points = &.{.{ .x = 1 }} } }) |value| {
        try std.testing.expectError(error.TomlInvalidTopLevelType, written(zerde.toml, value));
        try std.testing.expectError(error.BsonRootMustBeDocument, written(zerde.bson, value));
    }
    try std.testing.expectError(error.TomlNullUnsupported, written(zerde.toml, RootKind{ .nothing = {} }));
    try std.testing.expectError(error.BsonRootMustBeDocument, written(zerde.bson, RootKind{ .nothing = {} }));
    const point: ?struct { x: u8 } = null;
    try std.testing.expectError(error.TomlNullUnsupported, written(zerde.toml, point));
    try std.testing.expectError(error.BsonRootMustBeDocument, written(zerde.bson, point));
}

test "TOML writes a union inline, and at the root as a table of one member" {
    const bytes = try written(zerde.toml, Holder{ .one = .{ .point = .{ .x = 1, .y = -2 } }, .many = &.{ .unit, .{ .int = 7 } } });
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("one = { point = { x = 1, y = -2 } }\nmany = [\"unit\", { int = 7 }]\n", bytes);
    const root = try written(zerde.toml, Payload{ .point = .{ .x = 1, .y = -2 } });
    defer allocator.free(root);
    try std.testing.expectEqualStrings("[point]\nx = 1\ny = -2\n", root);
}

test "the binary format writes a union as the number of its tag and then the payload" {
    const bytes = try written(zerde.bin, [_]Inner{ .unit, .{ .byte = 9 } });
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 9 }, bytes[bytes.len - 3 ..]);
    const Three = union(enum) { unit, byte: u8, other };
    try expectRefused(zerde.bin, Three, error.InvalidEnumTag, &.{3});
    // A value without a name of a non-exhaustive tag type is no variant.
    const Tag = enum(u8) { a, b, _ };
    const Open = union(Tag) { a, b: u8 };
    try expectRefused(zerde.bin, Open, error.InvalidEnumTag, &.{2});
    try expectRoundtrip(zerde.bin, Open, .{ .b = 4 });
}

test "a union refuses a second entry and an unknown name in each format" {
    // Hand-written: {"int": 1, "text": "a"} and {"other": 1}.
    const T = struct { one: Inner };
    try expectRefused(zerde.msgpack, T, error.LengthMismatch, "\x81\xa3one\x82\xa4byte\x01\xa4unit\x01");
    try expectRefused(zerde.msgpack, T, error.InvalidEnumTag, "\x81\xa3one\x81\xa3nil\x01");
    try expectRefused(zerde.yaml, T, error.LengthMismatch, "one:\n  byte: 1\n  unit: 1\n");
    try expectRefused(zerde.yaml, T, error.InvalidEnumTag, "one:\n  nil: 1\n");
    try expectRefused(zerde.toml, T, error.LengthMismatch, "one = { byte = 1, unit = 1 }\n");
    try expectRefused(zerde.toml, T, error.InvalidEnumTag, "one = { nil = 1 }\n");
    try expectRefused(zerde.zon, T, error.LengthMismatch, ".{ .one = .{ .byte = 1, .unit = 1 } }");
    try expectRefused(zerde.zon, T, error.InvalidEnumTag, ".{ .one = .nil }");
    // A variant with a payload has no bare name, and one without has no entry.
    try expectRefused(zerde.zon, T, error.InvalidEnumTag, ".{ .one = .byte }");
    try expectRefused(zerde.yaml, T, error.InvalidEnumTag, "one:\n  unit: 1\n");
}

// ---- what other encoders write ----------------------------------------------------------------------------------------

const Shape = union(enum) { none, int: i32, text: []const u8, list: []const u16, point: Point };
const Shapes = struct { one: Shape, many: []const Shape };
const shapes: Shapes = .{ .one = .{ .point = .{ .x = 1, .y = -2 } }, .many = &.{ .none, .{ .int = 7 }, .{ .text = "a" }, .{ .list = &.{ 1, 300 } } } };

const Loose = union(enum) {
    int: i64,
    float: f64,
    text: []const u8,
    point: Point,
    pub const serde = .{ .union_repr = .untagged };
};
const Looses = struct { v: []const Loose };
const looses: Looses = .{ .v = &.{ .{ .int = 2 }, .{ .float = 2.0 }, .{ .text = "2" }, .{ .point = .{ .x = 1, .y = 2 } } } };

test "MessagePack reads the unions of rmp-serde" {
    // rmp-serde 1.3.1: rmp_serde::to_vec_named of an externally tagged and of an untagged serde enum.
    try expectRead(zerde.msgpack, Shapes, shapes, "\x82\xa3one\x81\xa5point\x82\xa1x\x01\xa1y\xfe\xa4many\x94\xa4none\x81\xa3int\x07" ++
        "\x81\xa4text\xa1a\x81\xa4list\x92\x01\xcd\x01\x2c");
    try expectRead(zerde.msgpack, Looses, looses, "\x81\xa1v\x94\x02\xcb\x40\x00\x00\x00\x00\x00\x00\x00\xa12\x82\xa1x\x01\xa1y\x02");
}

test "BSON reads the unions of the Rust bson crate" {
    // bson 3.1.0: bson::serialize_to_vec of an externally tagged and of an untagged serde enum.
    var bytes: [134]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, "86000000036f6e65001f00000003706f696e74001300000010780001000000107900feffffff0000046d616e790057000000023000050000006e6f6e65000331000e00000010696e7400070000000003320011000000027465787400020000006100000333001e000000046c6973740013000000103000010000001031002c01000000000000");
    try expectRead(zerde.bson, Shapes, shapes, &bytes);
    var loose: [66]u8 = undefined;
    _ = try std.fmt.hexToBytes(&loose, "420000000476003a00000012300002000000000000000131000000000000000040023200020000003200033300130000001078000100000010790002000000000000");
    try expectRead(zerde.bson, Looses, looses, &loose);
}

test "TOML reads the unions of toml-rs" {
    // toml 1.2.3 (Rust): toml::to_string of an externally tagged and of an untagged serde enum.
    try expectRead(zerde.toml, Shapes, shapes, "many = [\"none\", { int = 7 }, { text = \"a\" }, { list = [1, 300] }]\n\n[one.point]\nx = 1\ny = -2\n");
    try expectRead(zerde.toml, Looses, looses, "v = [2, 2.0, \"2\", { x = 1, y = 2 }]\n");
}

test "YAML reads the unions of PyYAML" {
    // PyYAML 6.0.5: yaml.safe_dump({"one": {"point": {"x": 1, "y": -2}}, "many": ["none", {"int": 7}, {"text": "a"}, {"list": [1, 300]}]})
    try expectRead(zerde.yaml, Shapes, shapes, "many:\n- none\n- int: 7\n- text: a\n- list:\n  - 1\n  - 300\none:\n  point:\n    x: 1\n    y: -2\n");
    // PyYAML 6.0.5: yaml.safe_dump({"v": [2, 2.0, "2", {"x": 1, "y": 2}]})
    try expectRead(zerde.yaml, Looses, looses, "v:\n- 2\n- 2.0\n- '2'\n- x: 1\n  y: 2\n");
}

test "ZON reads the unions of std.zon" {
    // Zig 0.17.1: std.zon.stringify.serialize of a tagged union with .{ .whitespace = true }
    try expectRead(zerde.zon, Shapes, shapes,
        \\.{ .one = .{ .point = .{ .x = 1, .y = -2 } }, .many = .{
        \\    .none,
        \\    .{ .int = 7 },
        \\    .{ .text = "a" },
        \\    .{ .list = .{ 1, 300 } },
        \\} }
    );
    // Zig 0.17.1: std.zon.stringify.serialize(.{ .v = .{ 2, @as(f64, 2.0), "2", Point{ .x = 1, .y = 2 } } }, ...)
    // std.zon writes the float 2.0 as `2`, so it is an integer to any reader.
    try expectRead(zerde.zon, Looses, .{ .v = &.{ .{ .int = 2 }, .{ .int = 2 }, .{ .text = "2" }, .{ .point = .{ .x = 1, .y = 2 } } } }, ".{.v=.{2,2,\"2\",.{.x=1,.y=2}}}");
}

test "std.zon reads the unions that zerde writes" {
    const bytes = try written(zerde.zon, shapes);
    defer allocator.free(bytes);
    const terminated = try allocator.dupeSentinel(u8, bytes, 0);
    defer allocator.free(terminated);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const got = try std.zon.parse.fromSlice(Shapes, .{ .gpa = allocator, .arena = arena.allocator(), .source = terminated, .diagnostics = &diagnostics });
    try std.testing.expectEqualDeep(shapes, got);
}

// ---- untagged unions in the formats that have them now ----------------------------------------------------------------

const Scalar = union(enum) {
    none,
    flag: bool,
    int: i64,
    float: f64,
    text: []const u8,
    list: []const u16,
    point: struct { x: i32 },
    pub const serde = .{ .union_repr = .untagged };
};

test "an untagged union goes through MessagePack, BSON, TOML and YAML and back" {
    const values: []const Scalar = &.{
        .{ .flag = false }, .{ .int = 300 },     .{ .int = -1 },          .{ .float = 2.0 }, .{ .float = -0.0 },
        .{ .text = "1" },   .{ .text = "true" }, .{ .list = &.{ 1, 2 } }, .{ .list = &.{} }, .{ .point = .{ .x = 5 } },
    };
    const T = struct { v: []const Scalar };
    inline for (.{ zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml }) |Format| try expectRoundtrip(Format, T, .{ .v = values });
    inline for (.{ zerde.msgpack, zerde.bson, zerde.yaml }) |Format| try expectRoundtrip(Format, T, .{ .v = &.{ .none, .none } });
    try std.testing.expectError(error.TomlNullUnsupported, written(zerde.toml, T{ .v = &.{.none} }));
}

test "an untagged union with an integer and a float variant goes by the token and the range in each format" {
    const Number = union(enum) {
        small: u8,
        big: f64,
        pub const serde = .{ .union_repr = .untagged };
    };
    const T = struct { v: []const Number };
    const expected: T = .{ .v = &.{ .{ .small = 255 }, .{ .big = 256 }, .{ .big = -1 }, .{ .big = 2 } } };
    // Hand-written: 255, 256, -1 and the float 2.0.
    try expectRead(zerde.msgpack, T, expected, "\x81\xa1v\x94\xcc\xff\xcd\x01\x00\xff\xcb\x40\x00\x00\x00\x00\x00\x00\x00");
    // pymongo 4.20.3: bson.encode({"v": [255, 256, -1, 2.0]})
    var bytes: [45]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, "2d00000004760025000000103000ff00000010310000010000103200ffffffff01330000000000000000400000");
    try expectRead(zerde.bson, T, expected, &bytes);
    try expectRead(zerde.toml, T, expected, "v = [255, 256, -1, 2.0]\n");
    try expectRead(zerde.yaml, T, expected, "v: [255, 256, -1, 2.0]\n");
    try expectRead(zerde.zon, T, expected, ".{ .v = .{ 255, 256, -1, 2.0 } }");
    try expectRead(zerde.zon, T, .{ .v = &.{ .{ .small = 'a' }, .{ .big = std.math.inf(f64) } } }, ".{ .v = .{ 'a', inf } }");
    inline for (.{ zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml, zerde.zon }) |Format| try expectRoundtrip(Format, T, expected);
}

test "ZON writes a whole float of an untagged union with a point" {
    const Number = union(enum) {
        int: i64,
        float: f64,
        pub const serde = .{ .union_repr = .untagged };
    };
    const T = []const Number;
    const value: T = &.{ .{ .int = 2 }, .{ .float = 2 }, .{ .float = -0.0 }, .{ .float = 1e300 }, .{ .float = 0.5 }, .{ .float = std.math.inf(f64) } };
    try expectRoundtrip(zerde.zon, T, value);
    const bytes = try written(zerde.zon, value[0..3]);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(".{2,2.0,-0.0}", bytes);
}

test "ZON's `.{}` is the empty list or the empty object of the union, whichever it takes" {
    const Lists = union(enum) {
        none,
        list: []const u16,
        text: []const u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Objects = union(enum) {
        point: struct { x: i32 = 0 },
        text: []const u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    try expectRead(zerde.zon, struct { l: Lists, o: Objects }, .{ .l = .{ .list = &.{} }, .o = .{ .point = .{} } }, ".{ .l = .{}, .o = .{} }");
    try expectRoundtrip(zerde.zon, Lists, .{ .list = &.{} });
    try expectRoundtrip(zerde.zon, Lists, .{ .list = &.{3} });
    // An object is not the empty list.
    try expectRefused(zerde.zon, Lists, error.UnexpectedType, ".{ .x = 1 }");
    // A list is not the empty object.
    try expectRefused(zerde.zon, Objects, error.UnexpectedType, ".{ 1 }");
}

test "YAML writes a root mapping without entries as `{}`, so a value there is not read as null" {
    const P = struct { x: ?i32 = null };
    const U = union(enum) {
        none,
        point: P,
        pub const serde = .{ .union_repr = .untagged };
    };
    inline for (.{ U, ?P }) |T| {
        const value: T = if (T == U) .{ .point = .{} } else .{};
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(zerde.yaml, &out.writer, value, .{ .omit_null_fields = true }, .{});
        try std.testing.expectEqualStrings("{}", out.written());
        try expectRead(zerde.yaml, T, value, out.written());
    }
    // Other programs write an empty file for a mapping without entries.
    try expectRead(zerde.yaml, P, .{}, "");
}

test "zerde writes a union as serde's encoders do" {
    const v: []const Shape = &.{ .none, .{ .int = 7 }, .{ .text = "a" }, .{ .list = &.{ 1, 300 } } };
    var buffer: [128]u8 = undefined;
    // serde reads a union over ciborium from a definite map of one entry only, not from an indefinite one.
    // ciborium 0.2.2: ciborium::into_writer of the same serde enum values
    try expectWritten(zerde.cbor, v, try std.fmt.hexToBytes(&buffer, "84646e6f6e65a163696e7407a164746578746161a1646c697374820119012c"));
    // rmp-serde 1.3.1: rmp_serde::to_vec_named
    try expectWritten(zerde.msgpack, v, try std.fmt.hexToBytes(&buffer, "94a46e6f6e6581a3696e740781a474657874a16181a46c6973749201cd012c"));
    // bson 3.1.0: bson::serialize_to_vec of a struct { v: Vec<Shape> }
    try expectWritten(zerde.bson, @as(struct { v: []const Shape }, .{ .v = v }), try std.fmt.hexToBytes(&buffer, "5f00000004760057000000023000050000006e6f6e65000331000e00000010696e7400070000000003320011000000027465787400020000006100000333001e000000046c6973740013000000103000010000001031002c01000000000000"));
    // The head is the same around a payload that is an indefinite map itself.
    const point = try written(zerde.cbor, shapes.one);
    defer allocator.free(point);
    try std.testing.expectEqualSlices(u8, "\xa1\x65point\xbf\x61x\x01\x61y\x21\xff", point);
}

fn expectWritten(comptime Format: type, value: anytype, expected: []const u8) !void {
    const bytes = try written(Format, value);
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
}

test "an enum in an untagged union comes back as itself in every format that has them" {
    const Named = union(enum) {
        color: Color,
        list: []const u16,
        pub const serde = .{ .union_repr = .untagged };
    };
    const T = struct { v: []const Named };
    const value: T = .{ .v = &.{ .{ .color = .green }, .{ .color = .red }, .{ .list = &.{1} } } };
    inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml, zerde.zon }) |Format| try expectRoundtrip(Format, T, value);
    // rmp-serde writes the name of a variant, and zerde its number: a read takes both.
    try expectRead(zerde.msgpack, T, .{ .v = &.{.{ .color = .green }} }, "\x81\xa1v\x91\xa5green");
    // Where an enum is written as its name, an integer variant goes beside it.
    const Either = union(enum) {
        color: Color,
        int: i64,
        pub const serde = .{ .union_repr = .untagged };
    };
    inline for (.{ zerde.json, zerde.cbor, zerde.bson, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        try expectRoundtrip(Format, struct { v: Either }, .{ .v = .{ .color = .green } });
        try expectRoundtrip(Format, struct { v: Either }, .{ .v = .{ .int = 1 } });
    }
}

test "BSON writes a variant without a payload as text, which may hold a NUL byte" {
    const Doc = struct { c: union(enum) {
        a,
        pub const serde = .{ .fields = .{ .a = .{ .rename = "a\x00b" } } };
    } };
    const bytes = try written(zerde.bson, Doc{ .c = .a });
    defer allocator.free(bytes);
    const again = try zerde.parseSlice(zerde.bson, Doc, allocator, bytes);
    try std.testing.expectEqual(Doc{ .c = .a }, again);
}

test "a name that is not put out may be one that the format cannot spell" {
    // MessagePack writes an enum as its number.
    const Held = struct { x: enum { @"\xff" } };
    const packed_bytes = try written(zerde.msgpack, Held{ .x = .@"\xff" });
    defer allocator.free(packed_bytes);
    try std.testing.expectEqual(Held{ .x = .@"\xff" }, try zerde.parseSlice(zerde.msgpack, Held, allocator, packed_bytes));
    // The binary format has no names, and a struct by position is written without them.
    const bytes = try written(zerde.bin, struct { @"\xff": u8 }{ .@"\xff" = 1 });
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{1}, bytes);
    const Pair = struct {
        a: u8,
        pub const serde = .{ .struct_repr = .array, .fields = .{ .a = .{ .rename = "" } } };
    };
    const Doc = struct { p: Pair };
    const text = try written(zerde.zon, Doc{ .p = .{ .a = 1 } });
    defer allocator.free(text);
    try std.testing.expectEqualStrings(".{.p=.{1}}", text);
    try std.testing.expectEqual(Doc{ .p = .{ .a = 1 } }, try zerde.parseSlice(zerde.zon, Doc, allocator, text));
}
