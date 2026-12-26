//! `limits` of a read config, the same four in every format: an input at each limit is read, and one above it is refused.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

const Format = struct {
    format: type,
    /// The containers open at once, the items, and the error of one container too many, in the encoded `Doc`.
    depth: usize,
    items: usize,
    too_deep: anyerror,
    bytes: usize,
};

/// Three containers, the keys `name` and `list`, and a text of five bytes. The binary format writes no key, and bounds its
/// arrays alone.
const formats = [_]Format{
    .{ .format = zerde.json, .depth = 3, .items = 8, .bytes = 31, .too_deep = error.JsonNestingTooDeep },
    .{ .format = zerde.cbor, .depth = 3, .items = 8, .bytes = 22, .too_deep = error.CborNestingTooDeep },
    .{ .format = zerde.msgpack, .depth = 3, .items = 8, .bytes = 21, .too_deep = error.MsgpackNestingTooDeep },
    .{ .format = zerde.bson, .depth = 3, .items = 8, .bytes = 54, .too_deep = error.BsonNestingTooDeep },
    .{ .format = zerde.toml, .depth = 3, .items = 8, .bytes = 31, .too_deep = error.TomlNestingTooDeep },
    .{ .format = zerde.yaml, .depth = 3, .items = 8, .bytes = 30, .too_deep = error.YamlNestingTooDeep },
    .{ .format = zerde.zon, .depth = 3, .items = 8, .bytes = 32, .too_deep = error.ZonNestingTooDeep },
    .{ .format = zerde.bin, .depth = 2, .items = 6, .bytes = 10, .too_deep = error.BinaryNestingTooDeep },
};

const Doc = struct { name: []const u8, list: []const []const u32 };
const doc: Doc = .{ .name = "Ada42", .list = &.{&.{ 1, 2 }} };

fn encode(comptime Target: type, value: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(Target, &out.writer, value, .{ .bytes = .list }, .{});
    return out;
}

fn read(comptime Target: type, comptime T: type, input: []const u8, comptime limits: anytype) !void {
    const got = try zerde.parseSliceWith(Target, T, allocator, input, .{ .bytes = .list }, .{ .limits = limits });
    zerde.free(allocator, got);
}

/// `input` is read with the limit `at`, and refused with `below`, which is one less.
fn expectAt(comptime Target: type, comptime T: type, input: []const u8, comptime at: anytype, comptime below: anytype, expected: anyerror) !void {
    try read(Target, T, input, at);
    try std.testing.expectError(expected, read(Target, T, input, below));
}

test "max_depth, max_items and max_string_len hold in every format" {
    inline for (formats) |f| {
        var out = try encode(f.format, doc);
        defer out.deinit();
        try expectAt(f.format, Doc, out.written(), .{ .max_depth = f.depth }, .{ .max_depth = f.depth - 1 }, f.too_deep);
        try expectAt(f.format, Doc, out.written(), .{ .max_items = f.items }, .{ .max_items = f.items - 1 }, error.TooManyItems);
        try expectAt(f.format, Doc, out.written(), .{ .max_string_len = 5 }, .{ .max_string_len = 5 - 1 }, error.StringTooLong);
    }
}

test "a key counts for max_string_len" {
    const Keyed = struct { abcdef: u8 };
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, Keyed{ .abcdef = 1 });
            defer out.deinit();
            try expectAt(f.format, Keyed, out.written(), .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
        }
    }
}

test "the items, the strings and the depth of a skipped member count too" {
    const Nothing = struct {};
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, doc);
            defer out.deinit();
            try expectAt(f.format, Nothing, out.written(), .{ .max_items = f.items }, .{ .max_items = f.items - 1 }, error.TooManyItems);
            try expectAt(f.format, Nothing, out.written(), .{ .max_string_len = 5 }, .{ .max_string_len = 5 - 1 }, error.StringTooLong);
            // A TOML read bounds what it skips by the arrays and inline tables of the document alone.
            const depth = if (f.format == zerde.toml) 2 else 3;
            try expectAt(f.format, Nothing, out.written(), .{ .max_depth = depth }, .{ .max_depth = depth - 1 }, f.too_deep);
        }
    }
}

test "max_input_bytes bounds a read from a reader, and no slice" {
    inline for (formats) |f| {
        var out = try encode(f.format, doc);
        defer out.deinit();
        const input = out.written();
        try std.testing.expectEqual(f.bytes, input.len);
        var reader: std.Io.Reader = .fixed(input);
        const got = try zerde.deserializeWith(f.format, Doc, allocator, &reader, .{}, .{ .limits = .{ .max_input_bytes = f.bytes } });
        zerde.free(allocator, got);
        var long: std.Io.Reader = .fixed(input);
        try std.testing.expectError(error.StreamTooLong, zerde.deserializeWith(f.format, Doc, allocator, &long, .{}, .{ .limits = .{ .max_input_bytes = f.bytes - 1 } }));
        try read(f.format, Doc, input, .{ .max_input_bytes = f.bytes - 1 });
    }
}

test "the bytes of a list count for max_string_len, as those of a byte string do" {
    const Blob = struct { b: zerde.ByteString };
    const Items = struct { b: []const u32 };
    inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml, zerde.zon }) |Target| {
        var out = try encode(Target, Items{ .b = &.{ 1, 2, 3 } });
        defer out.deinit();
        try expectAt(Target, Blob, out.written(), .{ .max_string_len = 3 }, .{ .max_string_len = 3 - 1 }, error.StringTooLong);
    }
}

test "a root that is one value counts for max_items and max_string_len" {
    const text: []const u8 = "abc";
    inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.yaml, zerde.zon, zerde.bin }) |Target| {
        var out = try encode(Target, text);
        defer out.deinit();
        try expectAt(Target, []const u8, out.written(), .{ .max_items = 1 }, .{ .max_items = 1 - 1 }, error.TooManyItems);
        try expectAt(Target, []const u8, out.written(), .{ .max_string_len = 3 }, .{ .max_string_len = 3 - 1 }, error.StringTooLong);
    }
}

test "a limit stated in a typed read config holds" {
    var out = try encode(zerde.msgpack, doc);
    defer out.deinit();
    const config: zerde.msgpack.ReadConfig = .{ .limits = .{ .max_items = 7 } };
    try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(zerde.msgpack, Doc, allocator, out.written(), .{}, config));
}

test "the data of a native item counts for max_string_len, a timestamp's and an item of a fixed size not" {
    const Ext = struct { e: zerde.msgpack.Ext };
    var ext = try encode(zerde.msgpack, Ext{ .e = .{ .type = 1, .data = "abcd" } });
    defer ext.deinit();
    try expectAt(zerde.msgpack, Ext, ext.written(), .{ .max_string_len = 4 }, .{ .max_string_len = 4 - 1 }, error.StringTooLong);
    try expectAt(zerde.msgpack, struct {}, ext.written(), .{ .max_string_len = 4 }, .{ .max_string_len = 4 - 1 }, error.StringTooLong);

    // A timestamp of twelve bytes, under a key of one.
    const Stamp = struct { t: zerde.Timestamp };
    var stamp = try encode(zerde.msgpack, Stamp{ .t = .{ .nanoseconds = -1 } });
    defer stamp.deinit();
    try read(zerde.msgpack, Stamp, stamp.written(), .{ .max_string_len = 1 });
    try read(zerde.msgpack, struct {}, stamp.written(), .{ .max_string_len = 1 });

    const Element = struct { e: zerde.bson.Element };
    // A binary of subtype 4, and JavaScript code, whose text has a length of its own.
    inline for (.{ .{ 0x05, "\x04\x00\x00\x00\x04abcd", 4 }, .{ 0x0D, "\x05\x00\x00\x00abcd\x00", 4 }, .{ 0x0B, "abcd\x00i\x00", 4 } }) |case| {
        var out = try encode(zerde.bson, Element{ .e = .{ .type = case[0], .data = case[1] } });
        defer out.deinit();
        try expectAt(zerde.bson, Element, out.written(), .{ .max_string_len = case[2] }, .{ .max_string_len = case[2] - 1 }, error.StringTooLong);
        try expectAt(zerde.bson, struct {}, out.written(), .{ .max_string_len = case[2] }, .{ .max_string_len = case[2] - 1 }, error.StringTooLong);
    }
    const Id = struct { i: zerde.bson.ObjectId };
    var id = try encode(zerde.bson, Id{ .i = .{ .bytes = @splat(7) } });
    defer id.deinit();
    try read(zerde.bson, Id, id.written(), .{ .max_string_len = 1 });

    const Local = struct { l: zerde.toml.Local };
    try expectAt(zerde.toml, Local, "l = 07:32:00\n", .{ .max_string_len = 8 }, .{ .max_string_len = 8 - 1 }, error.StringTooLong);
    try read(zerde.toml, Stamp, "t = 1979-05-27T07:32:00Z\n", .{ .max_string_len = 1 });

    // Tag 100 around a byte string of four bytes.
    const Raw = struct { r: zerde.cbor.Raw };
    try expectAt(zerde.cbor, Raw, "\xa1\x61r\xd8\x64\x44abcd", .{ .max_string_len = 4 }, .{ .max_string_len = 4 - 1 }, error.StringTooLong);
}

test "every kind of value the binary format reads counts for max_items" {
    const Kinds = struct { a: bool, b: f32, c: ?u8, d: zerde.Timestamp, e: [2]u8, f: []const u8, g: u8 };
    var out = try encode(zerde.bin, Kinds{ .a = true, .b = 1, .c = null, .d = .{ .nanoseconds = 1 }, .e = .{ 1, 2 }, .f = "x", .g = 1 });
    defer out.deinit();
    try expectAt(zerde.bin, Kinds, out.written(), .{ .max_items = 8 }, .{ .max_items = 7 }, error.TooManyItems);
}

test "a skipped map counts its keys and values, and holds its keys to max_string_len" {
    const Nested = struct { m: struct { abcdef: u8 } };
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, Nested{ .m = .{ .abcdef = 1 } });
            defer out.deinit();
            try expectAt(f.format, struct {}, out.written(), .{ .max_items = 5 }, .{ .max_items = 4 }, error.TooManyItems);
            try expectAt(f.format, struct {}, out.written(), .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
        }
    }
}

test "a text in a list, a word and an enum literal are held to max_string_len" {
    const List = struct { l: []const []const u8 };
    inline for (.{ zerde.toml, zerde.yaml, zerde.zon }) |Target| {
        var out = try encode(Target, List{ .l = &.{"abcdef"} });
        defer out.deinit();
        try expectAt(Target, List, out.written(), .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
    }
    // YAML 1.1's `yes` is text, which a `bool` field also reads.
    try expectAt(zerde.yaml, struct { a: bool }, "a: yes\n", .{ .max_string_len = 3 }, .{ .max_string_len = 2 }, error.StringTooLong);
    const Letter = enum { abcdef };
    try expectAt(zerde.zon, struct { e: Letter }, ".{ .e = .abcdef }", .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
}

test "a TOML table that a header opens counts for max_depth when it is read" {
    const Tables = struct { a: struct { b: struct { c: u8 } } };
    try expectAt(zerde.toml, Tables, "[a.b]\nc = 1\n", .{ .max_depth = 3 }, .{ .max_depth = 2 }, error.TomlNestingTooDeep);
}

test "the old BSON binary subtype is held to max_string_len by the data it keeps" {
    var out = try encode(zerde.bson, struct { e: zerde.bson.Element }{ .e = .{ .type = 0x05, .data = "\x08\x00\x00\x00\x02\x04\x00\x00\x00abcd" } });
    defer out.deinit();
    try expectAt(zerde.bson, struct {}, out.written(), .{ .max_string_len = 4 }, .{ .max_string_len = 3 }, error.StringTooLong);
}

test "a dynamic read of a MessagePack timestamp is not held to max_string_len" {
    const Stamp = struct { t: zerde.Timestamp };
    var stamp = try encode(zerde.msgpack, Stamp{ .t = .{ .nanoseconds = -1 } });
    defer stamp.deinit();
    var value = try zerde.value.parseSliceWith(zerde.msgpack, allocator, stamp.written(), .{ .limits = .{ .max_string_len = 1 } });
    value.deinit(allocator);
}
