//! What `limits.max_string_len` counts and where: the data of native items, the texts of a document tree and of a list.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("limits_support.zig");
const allocator = support.allocator;
const encode = support.encode;
const read = support.read;
const expectAt = support.expectAt;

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

test "a TOML or YAML string that is too long is reported where it enters the document: a key, a plain text and a decoded one" {
    const Text = struct { a: []const u8 = "", b: []const u8 = "" };
    const cases = .{
        // A key of the input's own bytes.
        .{ zerde.toml, "a = \"x\"\nabcdef = 1\n", 18 },
        .{ zerde.yaml, "a: x\nabcdef: 1\n", 5 },
        // A text of the input's own bytes, and of two such the first.
        .{ zerde.toml, "a = \"x\"\nb = \"abcdef\"\nc = \"abcdefg\"\n", 20 },
        .{ zerde.yaml, "a: x\nb: abcdef\nc: abcdefg\n", 5 },
        // A decoded text, checked as the others are.
        .{ zerde.toml, "a = \"x\"\nb = \"abc\\u0064ef\"\n", 25 },
        .{ zerde.yaml, "a: x\nb: \"abc\\x64ef\"\n", 5 },
    };
    inline for (cases) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        const result = zerde.parseSliceWithDiagnostics(case[0], Text, allocator, case[1], &diagnostic, .{}, .{ .limits = .{ .max_string_len = 3 } });
        try std.testing.expectError(error.StringTooLong, result);
        try std.testing.expectEqual(@as(?usize, case[2]), diagnostic.location.offset);
    }
}

test "a YAML !!binary is held to max_string_len by the bytes it stands for, however it is written" {
    // PyYAML's block form, a quoted text with an escape and a plain text over two lines, each of `hello`.
    for ([_][]const u8{ "b: !!binary |\n  aGVsbG8=\n", "b: !!binary \"aGVs\\x62G8=\"\n", "b: !!binary aGVs\n  bG8=\n" }) |input| {
        try expectAt(zerde.yaml, struct { b: zerde.ByteString }, input, .{ .max_string_len = 5 }, .{ .max_string_len = 4 }, error.StringTooLong);
    }
}

test "of two strings that are too long the first is reported, a decoded one behind a plain one" {
    const Text = struct { a: []const u8 = "", b: []const u8 = "" };
    inline for (.{ .{ zerde.toml, "a = \"abcdef\"\nb = \"abc\\u0064ef\"\n", 12 }, .{ zerde.yaml, "a: abcdef\nb: \"abc\\x64ef\"\n", 0 } }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        const result = zerde.parseSliceWithDiagnostics(case[0], Text, allocator, case[1], &diagnostic, .{}, .{ .limits = .{ .max_string_len = 3 } });
        try std.testing.expectError(error.StringTooLong, result);
        try std.testing.expectEqual(@as(?usize, case[2]), diagnostic.location.offset);
    }
}

test "a YAML root that is a string too long is reported at its start" {
    var diagnostic: zerde.Diagnostic = .{};
    const result = zerde.parseSliceWithDiagnostics(zerde.yaml, []const u8, allocator, "# c\nabcdef\n", &diagnostic, .{}, .{ .limits = .{ .max_string_len = 3 } });
    try std.testing.expectError(error.StringTooLong, result);
    try std.testing.expectEqual(@as(?usize, 4), diagnostic.location.offset);
}
