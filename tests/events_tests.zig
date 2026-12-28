//! The pull readers, the value writers, and the hooks that use them.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const expectCborBytes = support.expectCborBytes;
const expectJsonText = support.expectJsonText;
const expectJsonError = support.expectJsonError;
const Opt = support.Opt;
const Id = support.Id;
const checkMetaCbor = support.checkMetaCbor;
const checkMetaJson = support.checkMetaJson;

// ---- pull reader ----------------------------------------------------------------------------------------------

/// The events of one item as text: `[` `]` `{` `}` for containers, `i5` integers, `f1.5` floats,
/// `"x"` text, `b:0102` bytes, and `[3` or `{2` when the format states a count.
fn describeEvents(reader: anytype) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (try reader.next()) |event| {
        switch (event) {
            .null => try out.appendSlice(allocator, "null "),
            .bool => |b| try out.appendSlice(allocator, if (b) "true " else "false "),
            .integer => |n| try out.print(allocator, "i{d} ", .{n}),
            .float => |f| try out.print(allocator, "f{d} ", .{f}),
            .text => |t| try out.print(allocator, "\"{s}\" ", .{t}),
            .bytes => |b| try out.print(allocator, "b:{x} ", .{b}),
            .array_begin => |n| if (n) |count| try out.print(allocator, "[{d} ", .{count}) else try out.appendSlice(allocator, "[ "),
            .array_end => try out.appendSlice(allocator, "] "),
            .map_begin => |n| if (n) |count| try out.print(allocator, "{{{d} ", .{count}) else try out.appendSlice(allocator, "{ "),
            .map_end => try out.appendSlice(allocator, "} "),
        }
    }
    return out.toOwnedSlice(allocator);
}

fn expectCborEvents(expected: []const u8, input: []const u8, comptime cfg: anytype) !void {
    var reader = try zerde.cbor.pullReader(allocator, input, cfg);
    defer reader.deinit();
    const text = try describeEvents(&reader);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
    try reader.finish();
}

fn expectJsonEvents(expected: []const u8, input: []const u8, comptime cfg: anytype) !void {
    var reader = try zerde.json.pullReader(allocator, input, cfg);
    defer reader.deinit();
    const text = try describeEvents(&reader);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
    try reader.finish();
}

test "a CBOR pull reader returns every kind of item in order" {
    // {1: "a", "k": [true, null, 1.5, h'01'], -3: {}} with counts stated.
    try expectCborEvents("{3 i1 \"a\" \"k\" [4 true null f1.5 b:01 ] i-3 {0 } } ", &.{ 0xa3, 0x01, 0x61, 'a', 0x61, 'k', 0x84, 0xf5, 0xf6, 0xf9, 0x3e, 0x00, 0x41, 0x01, 0x22, 0xa0 }, .{});
    // Indefinite containers and chunked strings: no counts, the chunks joined.
    try expectCborEvents("{ \"ab\" [ i1 i2 ] } ", &.{ 0xbf, 0x7f, 0x61, 'a', 0x61, 'b', 0xff, 0x9f, 0x01, 0x02, 0xff, 0xff }, .{});
    // Scalars at the top, a tag 55799 prefix, and an empty array.
    try expectCborEvents("i7 ", &.{0x07}, .{});
    try expectCborEvents("[0 ] ", &.{ 0xd9, 0xd9, 0xf7, 0x80 }, .{});
    try expectCborEvents("f-0 ", &.{ 0xf9, 0x80, 0x00 }, .{});
    try expectCborEvents("i18446744073709551615 ", &.{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{});
    try expectCborEvents("i-18446744073709551616 ", &.{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{});
}

test "a CBOR pull reader checks what a typed read does" {
    // A repeated key is found when its map ends, a strict read refuses unsorted keys at once.
    var dup = try zerde.cbor.pullReader(allocator, &.{ 0xa2, 0x01, 0x00, 0x01, 0x01 }, .{});
    defer dup.deinit();
    var count: usize = 0;
    const result = while (dup.next()) |event| : (count += 1) {
        if (event == null) break error.Ended;
    } else |err| err;
    try std.testing.expectEqual(@as(anyerror, error.DuplicateField), result);
    try std.testing.expectEqual(@as(usize, 5), count);

    var unsorted = try zerde.cbor.pullReader(allocator, &.{ 0xa2, 0x02, 0x00, 0x01, 0x00 }, strict);
    defer unsorted.deinit();
    _ = try unsorted.next(); // {
    _ = try unsorted.next(); // 2
    _ = try unsorted.next(); // 0
    try std.testing.expectError(error.NonDeterministicEncoding, unsorted.next());

    // Invalid UTF-8, indefinite lengths under strict, tags, limits.
    var bad = try zerde.cbor.pullReader(allocator, &.{ 0x62, 0xc3, 0x28 }, .{});
    defer bad.deinit();
    try std.testing.expectError(error.InvalidUtf8, bad.next());
    var indef = try zerde.cbor.pullReader(allocator, &.{ 0x9f, 0xff }, strict);
    defer indef.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, indef.next());
    var tagged = try zerde.cbor.pullReader(allocator, &.{ 0xc1, 0x00 }, .{});
    defer tagged.deinit();
    try std.testing.expectError(error.UnexpectedTag, tagged.next());
    var deep = try zerde.cbor.pullReader(allocator, &.{ 0x81, 0x81, 0x00 }, .{ .limits = .{ .max_depth = 1 } });
    defer deep.deinit();
    _ = try deep.next();
    try std.testing.expectError(error.CborNestingTooDeep, deep.next());
    var many = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x01, 0x02 }, .{ .limits = .{ .max_items = 2 } });
    defer many.deinit();
    _ = try many.next();
    _ = try many.next();
    try std.testing.expectError(error.TooManyItems, many.next());
    // A map key that is an array cannot be an event.
    var composite = try zerde.cbor.pullReader(allocator, &.{ 0xa1, 0x81, 0x01, 0x00 }, .{});
    defer composite.deinit();
    _ = try composite.next();
    try std.testing.expectError(error.UnexpectedType, composite.next());
    // Trailing bytes, and an unfinished item.
    var trailing = try zerde.cbor.pullReader(allocator, &.{ 0x01, 0x02 }, .{});
    defer trailing.deinit();
    _ = try trailing.next();
    try std.testing.expectEqual(@as(?zerde.Event, null), try trailing.next());
    try std.testing.expectError(error.TrailingCharacters, trailing.finish());
    var partial = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x01, 0x02 }, .{});
    defer partial.deinit();
    _ = try partial.next();
    try std.testing.expectError(error.UnexpectedEndOfInput, partial.finish());
}

test "skip consumes the next value whole, at any depth" {
    // {"a": [1, [2, 3]], "b": 4, "c": {"d": 5}}: skip "a"'s value, then read "b".
    const input = [_]u8{ 0xa3, 0x61, 'a', 0x82, 0x01, 0x82, 0x02, 0x03, 0x61, 'b', 0x04, 0x61, 'c', 0xa1, 0x61, 'd', 0x05 };
    var reader = try zerde.cbor.pullReader(allocator, &input, .{});
    defer reader.deinit();
    _ = try reader.next(); // {
    try std.testing.expectEqualStrings("a", (try reader.next()).?.text);
    try reader.skip();
    try std.testing.expectEqualStrings("b", (try reader.next()).?.text);
    try std.testing.expectEqual(@as(i128, 4), (try reader.next()).?.integer);
    try std.testing.expectEqualStrings("c", (try reader.next()).?.text);
    try reader.skip();
    try std.testing.expectEqual(zerde.Event.map_end, (try reader.next()).?);
    try std.testing.expectEqual(@as(?zerde.Event, null), try reader.next());
    try reader.finish();

    // Skipping at the top level takes the whole item, and skip checks it too.
    var whole = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x01, 0x62, 0xc3, 0x28 }, .{});
    defer whole.deinit();
    try std.testing.expectError(error.InvalidUtf8, whole.skip());
}

test "a JSON pull reader returns every kind of value in order" {
    try expectJsonEvents("{ \"a\" [ i1 f2.5 \"x\" ] \"b\" { \"c\" null } \"d\" true } ", "{\"a\":[1, 2.5,\"x\"] ,\"b\":{\"c\":null},\"d\":true}", .{});
    try expectJsonEvents("{ \"k\u{e9}\" i-7 } ", " { \"k\\u00e9\" : -7 } ", .{});
    try expectJsonEvents("[ ] ", "[]", .{});
    try expectJsonEvents("\"a\nb\" ", "\"a\\nb\"", .{});
    try expectJsonEvents("f100 ", "1e2", .{});
    try expectJsonEvents("{ } ", "{}", .{});
}

test "a JSON pull reader checks syntax, UTF-8, limits and trailing text" {
    var syntax = try zerde.json.pullReader(allocator, "{\"a\":}", .{});
    defer syntax.deinit();
    _ = try syntax.next();
    _ = try syntax.next();
    try std.testing.expectError(error.UnexpectedToken, syntax.next());
    var bad = try zerde.json.pullReader(allocator, "\"\xff\"", .{});
    defer bad.deinit();
    try std.testing.expectError(error.InvalidUtf8, bad.next());
    var deep = try zerde.json.pullReader(allocator, "[[1]]", .{ .limits = .{ .max_depth = 1 } });
    defer deep.deinit();
    _ = try deep.next();
    try std.testing.expectError(error.JsonNestingTooDeep, deep.next());
    var trailing = try zerde.json.pullReader(allocator, "1 2", .{});
    defer trailing.deinit();
    _ = try trailing.next();
    try std.testing.expectError(error.TrailingCharacters, trailing.finish());
    var partial = try zerde.json.pullReader(allocator, "[1", .{});
    defer partial.deinit();
    _ = try partial.next();
    _ = try partial.next();
    try std.testing.expectError(error.UnexpectedEndOfInput, partial.next());

    var reader = try zerde.json.pullReader(allocator, "{\"a\":[1,{\"b\":2}],\"c\":3}", .{});
    defer reader.deinit();
    _ = try reader.next();
    _ = try reader.next();
    try reader.skip();
    try std.testing.expectEqualStrings("c", (try reader.next()).?.text);
    try std.testing.expectEqual(@as(i128, 3), (try reader.next()).?.integer);
    try std.testing.expectEqual(zerde.Event.map_end, (try reader.next()).?);
    try reader.finish();
}

test "a pull reader counts each item once against max_items" {
    // A map, a key and its value are three items; an array key is refused, so keys are scalars.
    var reader = try zerde.cbor.pullReader(allocator, &.{ 0xa1, 0x01, 0x00 }, .{ .limits = .{ .max_items = 3 } });
    defer reader.deinit();
    while (try reader.next()) |_| {}
    var tight = try zerde.cbor.pullReader(allocator, &.{ 0xa1, 0x01, 0x00 }, .{ .limits = .{ .max_items = 2 } });
    defer tight.deinit();
    _ = try tight.next();
    _ = try tight.next();
    try std.testing.expectError(error.TooManyItems, tight.next());
    var json = try zerde.json.pullReader(allocator, "{\"a\":[1]}", .{ .limits = .{ .max_items = 4 } });
    defer json.deinit();
    while (try json.next()) |_| {}
    var json_tight = try zerde.json.pullReader(allocator, "{\"a\":[1]}", .{ .limits = .{ .max_items = 3 } });
    defer json_tight.deinit();
    _ = try json_tight.next();
    _ = try json_tight.next();
    _ = try json_tight.next();
    try std.testing.expectError(error.TooManyItems, json_tight.next());
}

test "a pull reader releases each joined string before the next, and finish needs a complete item" {
    // Two chunked strings, one after the other: both are freed (the testing allocator checks).
    try expectCborEvents("[ \"ab\" \"cd\" ] ", &.{ 0x9f, 0x7f, 0x61, 'a', 0x61, 'b', 0xff, 0x7f, 0x61, 'c', 0x61, 'd', 0xff, 0xff }, .{});
    try expectJsonEvents("[ \"a\nb\" \"c\nd\" ] ", "[\"a\\nb\",\"c\\nd\"]", .{});
    var json = try zerde.json.pullReader(allocator, "[1", .{});
    defer json.deinit();
    _ = try json.next();
    _ = try json.next();
    try std.testing.expectError(error.UnexpectedEndOfInput, json.finish());
}

// ---- value writer -----------------------------------------------------------------------------------------------

/// The type of the value writer of `Format` with `cfg`.
fn WriterOf(comptime Format: type, comptime cfg: anytype) type {
    return @TypeOf(Format.valueWriter(allocator, @as(*std.Io.Writer, undefined), cfg));
}

fn valueBytes(comptime Format: type, comptime cfg: anytype, build: *const fn (w: *WriterOf(Format, cfg)) anyerror!void) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var w = Format.valueWriter(allocator, &out.writer, cfg);
    defer w.deinit();
    try build(&w);
    try w.finish();
    return out.toOwnedSlice();
}

fn buildMixed(comptime Format: type) *const fn (w: *WriterOf(Format, .{})) anyerror!void {
    return struct {
        fn run(w: *WriterOf(Format, .{})) anyerror!void {
            try w.beginMap();
            try w.writeText("b");
            try w.beginArray();
            try w.writeInt(1);
            try w.writeFloat(2.5);
            try w.writeText("x");
            try w.endArray();
            try w.writeText("a");
            try w.writeNull();
            try w.writeText("cc");
            try w.beginMap();
            try w.writeText("z");
            try w.writeBool(true);
            try w.writeText("y");
            try w.writeBool(false);
            try w.endMap();
            try w.endMap();
        }
    }.run;
}

test "a CBOR value writer sorts maps on close and writes shortest floats" {
    const bytes = try valueBytes(zerde.cbor, .{ .deterministic = true }, buildMixed(zerde.cbor));
    defer allocator.free(bytes);
    // {"a": null, "b": [1, 2.5, "x"], "cc": {"y": false, "z": true}}: keys by encoded bytes, 2.5 as a half.
    try std.testing.expectEqualSlices(u8, &.{
        0xa3,
        0x61,
        'a',
        0xf6,
        0x61,
        'b',
        0x83,
        0x01,
        0xf9,
        0x41,
        0x00,
        0x61,
        'x',
        0x62,
        'c',
        'c',
        0xa2,
        0x61,
        'y',
        0xf4,
        0x61,
        'z',
        0xf5,
    }, bytes);
    // Without `deterministic` the entries keep their order, lengths are still definite, floats are doubles.
    const plain = try valueBytes(zerde.cbor, .{}, buildMixed(zerde.cbor));
    defer allocator.free(plain);
    try std.testing.expectEqualSlices(u8, &.{
        0xa3,
        0x61,
        'b',
        0x83,
        0x01,
        0xfb,
        0x40,
        0x04,
        0,
        0,
        0,
        0,
        0,
        0,
        0x61,
        'x',
        0x61,
        'a',
        0xf6,
        0x62,
        'c',
        'c',
        0xa2,
        0x61,
        'z',
        0xf5,
        0x61,
        'y',
        0xf4,
    }, plain);
}

test "a CBOR value writer's keys can be any item, ordered as RFC 8949 4.2.1 says" {
    const Build = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.beginMap();
            try w.writeText("a");
            try w.writeInt(1);
            try w.writeInt(-1);
            try w.writeInt(2);
            try w.writeInt(256);
            try w.writeInt(3);
            try w.writeBytes("x");
            try w.writeInt(4);
            try w.writeInt(24);
            try w.writeInt(5);
            try w.endMap();
        }
    };
    const bytes = try valueBytes(zerde.cbor, .{ .deterministic = true }, Build.run);
    defer allocator.free(bytes);
    // 24 (0x1818), 256 (0x190100), -1 (0x20), h'78' (0x4178), "a" (0x6161): by their encoded bytes.
    try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0x18, 0x18, 0x05, 0x19, 0x01, 0x00, 0x03, 0x20, 0x02, 0x41, 'x', 0x04, 0x61, 'a', 0x01 }, bytes);
}

test "a value writer refuses a repeated key, an unbalanced container and a missing value" {
    const Dup = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.beginMap();
            try w.writeInt(1);
            try w.writeNull();
            try w.writeInt(1);
            try w.writeNull();
            try w.endMap();
        }
    };
    try std.testing.expectError(error.DuplicateField, valueBytes(zerde.cbor, .{ .deterministic = true }, Dup.run));
    const Unclosed = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.beginArray();
        }
    };
    try std.testing.expectError(error.UnbalancedContainers, valueBytes(zerde.cbor, .{}, Unclosed.run));
    const Mismatch = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.beginArray();
            try w.endMap();
        }
    };
    try std.testing.expectError(error.UnbalancedContainers, valueBytes(zerde.cbor, .{}, Mismatch.run));
    const Dangling = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.beginMap();
            try w.writeText("k");
            try w.endMap();
        }
    };
    try std.testing.expectError(error.UnbalancedContainers, valueBytes(zerde.cbor, .{}, Dangling.run));
    const Stray = struct {
        fn run(w: *zerde.cbor.ValueWriter) anyerror!void {
            try w.endArray();
        }
    };
    try std.testing.expectError(error.UnbalancedContainers, valueBytes(zerde.cbor, .{}, Stray.run));
}

test "a JSON value writer keeps the given order, or sorts keys like deterministic CBOR" {
    const sorted = try valueBytes(zerde.json, .{ .key_order = .cbor }, buildMixed(zerde.json));
    defer allocator.free(sorted);
    try std.testing.expectEqualStrings("{\"a\":null,\"b\":[1,2.5,\"x\"],\"cc\":{\"y\":false,\"z\":true}}", sorted);
    const kept = try valueBytes(zerde.json, .{}, buildMixed(zerde.json));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("{\"b\":[1,2.5,\"x\"],\"a\":null,\"cc\":{\"z\":true,\"y\":false}}", kept);
    // Keys escape, an array of maps nests, bytes follow the config.
    const Build = struct {
        fn run(w: *WriterOf(zerde.json, .{ .bytes = .base64 })) anyerror!void {
            try w.beginArray();
            try w.beginMap();
            try w.writeText("k\"q");
            try w.writeBytes("\xff\x00");
            try w.endMap();
            try w.beginMap();
            try w.endMap();
            try w.writeRaw("{ \"raw\" : 1 }");
            try w.endArray();
        }
    };
    const nested = try valueBytes(zerde.json, .{ .bytes = .base64 }, Build.run);
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("[{\"k\\\"q\":\"/wA=\"},{},{ \"raw\" : 1 }]", nested);
}

test "a JSON value writer refuses what JSON cannot say" {
    const Dup = struct {
        fn run(w: *WriterOf(zerde.json, .{})) anyerror!void {
            try w.beginMap();
            try w.writeText("a");
            try w.writeNull();
            try w.writeText("a");
            try w.writeNull();
            try w.endMap();
        }
    };
    try std.testing.expectError(error.DuplicateField, valueBytes(zerde.json, .{}, Dup.run));
    const NumberKey = struct {
        fn run(w: *WriterOf(zerde.json, .{})) anyerror!void {
            try w.beginMap();
            try w.writeInt(1);
        }
    };
    try std.testing.expectError(error.UnexpectedType, valueBytes(zerde.json, .{}, NumberKey.run));
    const Nan = struct {
        fn run(w: *WriterOf(zerde.json, .{})) anyerror!void {
            try w.writeFloat(std.math.nan(f64));
        }
    };
    try std.testing.expectError(error.NonFiniteFloat, valueBytes(zerde.json, .{}, Nan.run));
    const Bad = struct {
        fn run(w: *WriterOf(zerde.json, .{ .bytes = .string })) anyerror!void {
            try w.writeBytes("\xff");
        }
    };
    try std.testing.expectError(error.InvalidUtf8, valueBytes(zerde.json, .{ .bytes = .string }, Bad.run));
    const Unclosed = struct {
        fn run(w: *WriterOf(zerde.json, .{})) anyerror!void {
            try w.beginMap();
        }
    };
    try std.testing.expectError(error.UnbalancedContainers, valueBytes(zerde.json, .{}, Unclosed.run));
}

test "a reader copied into a writer canonicalizes, and moves between formats" {
    // A lenient CBOR input in a scrambled spelling becomes the deterministic bytes a strict read accepts.
    const loose = [_]u8{ 0xbf, 0x61, 'b', 0x9f, 0x18, 0x01, 0xfb, 0x40, 0x04, 0, 0, 0, 0, 0, 0, 0xff, 0x61, 'a', 0x7f, 0x61, 'x', 0xff, 0xff };
    var reader = try zerde.cbor.pullReader(allocator, &loose, .{});
    defer reader.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
    defer writer.deinit();
    while (try reader.next()) |event| try writer.writeEvent(event);
    try writer.finish();
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x61, 'a', 0x61, 'x', 0x61, 'b', 0x82, 0x01, 0xf9, 0x41, 0x00 }, out.written());
    var strict_reader = try zerde.cbor.pullReader(allocator, out.written(), strict);
    defer strict_reader.deinit();
    while (try strict_reader.next()) |_| {}
    try strict_reader.finish();

    // The same item as JSON, and back: map order is the key order of the deterministic form.
    var again = try zerde.cbor.pullReader(allocator, out.written(), .{});
    defer again.deinit();
    var json_out: std.Io.Writer.Allocating = .init(allocator);
    defer json_out.deinit();
    var json_writer = zerde.json.valueWriter(allocator, &json_out.writer, .{ .bytes = .string });
    defer json_writer.deinit();
    while (try again.next()) |event| try json_writer.writeEvent(event);
    try json_writer.finish();
    try std.testing.expectEqualStrings("{\"a\":\"x\",\"b\":[1,2.5]}", json_out.written());
    var back = try zerde.json.pullReader(allocator, json_out.written(), .{});
    defer back.deinit();
    var cbor_out: std.Io.Writer.Allocating = .init(allocator);
    defer cbor_out.deinit();
    var cbor_writer = zerde.cbor.valueWriter(allocator, &cbor_out.writer, .{ .deterministic = true });
    defer cbor_writer.deinit();
    while (try back.next()) |event| try cbor_writer.writeEvent(event);
    try std.testing.expectEqualSlices(u8, out.written(), cbor_out.written());
}

test "a value writer's nesting is bounded" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var cbor = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer cbor.deinit();
    for (0..128) |_| try cbor.beginArray();
    try std.testing.expectError(error.CborNestingTooDeep, cbor.beginArray());
    var json = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer json.deinit();
    for (0..128) |_| try json.beginArray();
    try std.testing.expectError(error.JsonNestingTooDeep, json.beginArray());
}

test "a JSON value writer puts shorter keys first, as deterministic CBOR does" {
    const Build = struct {
        fn run(w: *WriterOf(zerde.json, .{})) anyerror!void {
            try w.beginMap();
            try w.writeText("aa");
            try w.writeInt(1);
            try w.writeText("b");
            try w.writeInt(2);
            try w.endMap();
        }
    };
    const bytes = try valueBytes(zerde.json, .{ .key_order = .cbor }, Build.run);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"b\":2,\"aa\":1}", bytes);
}

// ---- wire types with hooks --------------------------------------------------------------------------------------

/// A union written as `[tag, payload]` with an integer tag, the shape a fixed-layout union has on the wire.
const Cmd = union(enum) {
    ping,
    get: u32,
    both: struct { a: u32, b: u32 },

    pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!Cmd {
        _ = gpa;
        if (((try reader.next()) orelse return error.UnexpectedEndOfInput) != .array_begin) return error.UnexpectedType;
        const tag = switch ((try reader.next()) orelse return error.UnexpectedEndOfInput) {
            .integer => |n| n,
            else => return error.UnexpectedType,
        };
        const result: Cmd = switch (tag) {
            0 => .ping,
            1 => .{ .get = try integer(reader) },
            2 => .{ .both = .{ .a = try integer(reader), .b = try integer(reader) } },
            else => return error.InvalidEnumTag,
        };
        if (((try reader.next()) orelse return error.UnexpectedEndOfInput) != .array_end) return error.LengthMismatch;
        return result;
    }

    fn integer(reader: anytype) anyerror!u32 {
        return switch ((try reader.next()) orelse return error.UnexpectedEndOfInput) {
            .integer => |n| std.math.cast(u32, n) orelse error.IntegerOverflow,
            else => error.UnexpectedType,
        };
    }

    pub fn zerdeEncode(self: Cmd, encoder: anytype) anyerror!void {
        switch (self) {
            .ping => {
                try encoder.beginArray(1);
                try encoder.writeInt(0);
            },
            .get => |n| {
                try encoder.beginArray(2);
                try encoder.writeInt(1);
                try encoder.writeInt(n);
            },
            .both => |p| {
                try encoder.beginArray(3);
                try encoder.writeInt(2);
                try encoder.writeInt(p.a);
                try encoder.writeInt(p.b);
            },
        }
        try encoder.endArray();
    }
};

const Wired = struct {
    id: Id,
    maybe: Opt(u8),
    cmds: []const Cmd,
    note: ?Id = null,
};

test "a wire type with hooks reads and writes in CBOR and JSON" {
    const cmds = [_]Cmd{ .ping, .{ .get = 7 }, .{ .both = .{ .a = 1, .b = 2 } } };
    const value = Wired{ .id = .{ .n = 9 }, .maybe = .{ .value = 5 }, .cmds = &cmds, .note = .{ .n = 3 } };
    // Deterministic key order: id, cmds, note, maybe.
    const expected = [_]u8{ 0xa4, 0x62, 'i', 'd', 0x09, 0x64, 'c', 'm', 'd', 's', 0x83, 0x81, 0x00, 0x82, 0x01, 0x07, 0x83, 0x02, 0x01, 0x02, 0x64, 'n', 'o', 't', 'e', 0x03, 0x65, 'm', 'a', 'y', 'b', 'e', 0x81, 0x05 };
    try expectCborBytes(&expected, value, .{}, .{ .deterministic = true });
    try expectJsonText("{\"id\":9,\"maybe\":[5],\"cmds\":[[0],[1,7],[2,1,2]],\"note\":3}", value, .{}, .{});

    const cbor = try writeCbor(value, .{}, .{});
    var bytes = cbor;
    defer bytes.deinit();
    const from_cbor = try zerde.cbor.parseSlice(Wired, allocator, bytes.written());
    defer zerde.free(allocator, from_cbor);
    try std.testing.expectEqualDeep(value, from_cbor);
    const from_json = try zerde.json.parseSlice(Wired, allocator, "{ \"id\" : 9, \"maybe\" : [ 5 ], \"cmds\" : [[0],[1,7],[2,1,2]], \"note\":3 }");
    defer zerde.free(allocator, from_json);
    try std.testing.expectEqualDeep(value, from_json);

    // An empty optional and an omitted field.
    const empty = try zerde.json.parseSlice(Wired, allocator, "{\"id\":1,\"maybe\":[],\"cmds\":[]}");
    defer zerde.free(allocator, empty);
    try std.testing.expectEqual(@as(?u8, null), empty.maybe.value);
    try std.testing.expectEqual(@as(?Id, null), empty.note);
}

test "a decode hook's errors, and what it leaves unread, are errors" {
    try expectJsonError(Wired, error.IntegerOverflow, "{\"id\":4294967296,\"maybe\":[],\"cmds\":[]}");
    try expectJsonError(Wired, error.UnexpectedType, "{\"id\":\"x\",\"maybe\":[],\"cmds\":[]}");
    try expectJsonError(Wired, error.LengthMismatch, "{\"id\":1,\"maybe\":[1,2],\"cmds\":[]}");
    try expectJsonError(Wired, error.InvalidEnumTag, "{\"id\":1,\"maybe\":[],\"cmds\":[[9]]}");
    // A hook that stops short of the end of its item.
    const Short = struct {
        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = gpa;
            _ = try reader.next(); // the start of an array, and nothing more
            return .{};
        }
    };
    const Holder = struct { s: Short };
    try expectJsonError(Holder, error.HookIncomplete, "{\"s\":[1,2]}");
    const None = struct {
        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = gpa;
            _ = reader;
            return .{};
        }
    };
    try expectJsonError(struct { s: None }, error.HookIncomplete, "{\"s\":1}");
    // A hook that skips what it does not want reads past it whole.
    const Skip = struct {
        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = gpa;
            try reader.skip();
            return .{};
        }
    };
    const parsed = try zerde.json.parseSlice(struct { s: Skip, after: u8 }, allocator, "{\"s\":{\"a\":[1,{\"b\":2}]},\"after\":7}");
    try std.testing.expectEqual(@as(u8, 7), parsed.after);
}

test "a decode hook reads under the read's mode and limits" {
    const Doc = struct { id: Id, maybe: Opt(u8), cmds: []const Cmd };
    // Strict CBOR refuses an indefinite array inside a hook, as it does anywhere.
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Doc, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x65, 'm', 'a', 'y', 'b', 'e', 0x9f, 0xff, 0x64, 'c', 'm', 'd', 's', 0x80 }, .{}, strict));
    // A depth limit counts the container the hook opens.
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Doc, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x65, 'm', 'a', 'y', 'b', 'e', 0x80, 0x64, 'c', 'm', 'd', 's', 0x80 }, .{}, .{ .limits = .{ .max_depth = 1 } }));
}

/// A wire type that owns memory, with a hook to release it.
const NameList = struct {
    items: []const []const u8,

    pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!NameList {
        const begin = (try reader.next()) orelse return error.UnexpectedEndOfInput;
        if (begin != .array_begin) return error.UnexpectedType;
        var list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (list.items) |item| gpa.free(item);
            list.deinit(gpa);
        }
        while (try reader.next()) |event| {
            switch (event) {
                .array_end => return .{ .items = try list.toOwnedSlice(gpa) },
                .text => |t| try list.append(gpa, try gpa.dupe(u8, t)),
                else => return error.UnexpectedType,
            }
        }
        return error.UnexpectedEndOfInput;
    }

    pub fn zerdeEncode(self: NameList, encoder: anytype) anyerror!void {
        try encoder.beginArray(self.items.len);
        for (self.items) |item| try encoder.writeText(item);
        try encoder.endArray();
    }

    pub fn zerdeFree(self: NameList, gpa: std.mem.Allocator) void {
        for (self.items) |item| gpa.free(item);
        gpa.free(self.items);
    }
};

test "a wire type that owns memory is released by its zerdeFree, also after a failure" {
    const parsed = try zerde.json.parseSlice(struct { names: NameList, n: u8 }, allocator, "{\"names\":[\"a\",\"bc\"],\"n\":1}");
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.names.items.len);
    try std.testing.expectEqualStrings("bc", parsed.names.items[1]);
    // A later field fails: what the hook allocated is freed (the testing allocator checks).
    try expectJsonError(struct { names: NameList, n: u8 }, error.InvalidNumber, "{\"names\":[\"a\"],\"n\":\"x\"}");
    // And a hook that fails halfway frees its own partial list.
    try expectJsonError(struct { names: NameList }, error.UnexpectedType, "{\"names\":[\"a\",\"b\",1]}");
    try expectJsonText("{\"names\":[\"a\",\"bc\"],\"n\":1}", parsed, .{}, .{});
}

test "an encode hook for a map writes its entries in the order it chooses" {
    const Dict = struct {
        keys: []const []const u8,

        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.beginMap(self.keys.len);
            for (self.keys, 0..) |key, index| {
                try encoder.writeText(key);
                try encoder.writeInt(@intCast(index));
            }
            try encoder.endMap();
        }
    };
    // Deterministic CBOR needs the keys in the order of their encoded bytes: a, c, bb.
    const dict = Dict{ .keys = &.{ "a", "c", "bb" } };
    try expectCborBytes(&.{ 0xa3, 0x61, 'a', 0x00, 0x61, 'c', 0x01, 0x62, 'b', 'b', 0x02 }, dict, .{}, .{ .deterministic = true });
    try expectJsonText("{\"a\":0,\"c\":1,\"bb\":2}", dict, .{}, .{});
    // Without it the hook's order stands.
    const unsorted = Dict{ .keys = &.{ "a", "bb", "c" } };
    try expectCborBytes(&.{ 0xa3, 0x61, 'a', 0x00, 0x62, 'b', 'b', 0x01, 0x61, 'c', 0x02 }, unsorted, .{}, .{});
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &sink.writer, unsorted, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &sink.writer, Dict{ .keys = &.{ "a", "a" } }, .{}, .{ .deterministic = true }));
    // A JSON hook must write a key where a key is due, and close what it opens.
    const Bad = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.beginMap(1);
            try encoder.writeInt(1);
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.UnexpectedType, zerde.serializeWith(zerde.json, &out.writer, Bad{}, .{}, .{}));
}

test "a hook that ends on a decoded string leaves nothing allocated" {
    const Label = struct {
        len: usize,

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = gpa;
            return switch ((try reader.next()) orelse return error.UnexpectedEndOfInput) {
                .text => |t| .{ .len = t.len },
                else => error.UnexpectedType,
            };
        }
    };
    // The escape makes the reader own the joined text until the hook is done with it.
    const parsed = try zerde.json.parseSlice(struct { label: Label }, allocator, "{\"label\":\"a\\nb\"}");
    try std.testing.expectEqual(@as(usize, 3), parsed.label.len);
}

// ---- a pull reader's raw span, and a validator for a kept item --------------------------------------------

test "a pull reader returns the span of the next item" {
    // [1, {"a": [2, 3]}, "x"]: raw at the root, as an element, and as a map value.
    const input = [_]u8{ 0x83, 0x01, 0xa1, 0x61, 'a', 0x82, 0x02, 0x03, 0x61, 'x' };
    var whole = try zerde.cbor.pullReader(allocator, &input, .{});
    defer whole.deinit();
    try std.testing.expectEqualSlices(u8, &input, try whole.raw());
    try whole.finish();
    try std.testing.expectError(error.UnexpectedEndOfInput, whole.raw());

    // One item only: a second one is not the reader's to take.
    var two = try zerde.cbor.pullReader(allocator, &.{ 0x01, 0x02 }, .{});
    defer two.deinit();
    try std.testing.expectEqualSlices(u8, &.{0x01}, try two.raw());
    try std.testing.expectError(error.UnexpectedEndOfInput, two.raw());
    try std.testing.expectError(error.TrailingCharacters, two.finish());
    var json_two = try zerde.json.pullReader(allocator, "1 2", .{});
    defer json_two.deinit();
    try std.testing.expectEqualStrings("1", try json_two.raw());
    try std.testing.expectError(error.UnexpectedEndOfInput, json_two.raw());
    try std.testing.expectError(error.TrailingCharacters, json_two.finish());

    var pull = try zerde.cbor.pullReader(allocator, &input, .{});
    defer pull.deinit();
    try std.testing.expect((try pull.next()).? == .array_begin);
    try std.testing.expectEqualSlices(u8, &.{0x01}, try pull.raw());
    try std.testing.expect((try pull.next()).? == .map_begin);
    // A map key is not a value.
    try std.testing.expectError(error.UnexpectedType, pull.raw());
    const key = (try pull.next()).?;
    try std.testing.expectEqualStrings("a", key.text);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x02, 0x03 }, try pull.raw());
    try std.testing.expect((try pull.next()).? == .map_end);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 'x' }, try pull.raw());
    // The array has ended where a value was due.
    try std.testing.expectError(error.UnexpectedType, pull.raw());
    try pull.finish();

    // The item is checked as the mode says.
    var strict_pull = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x18, 0x01, 0x02 }, zerde.cbor.ReadConfig{ .mode = .strict });
    defer strict_pull.deinit();
    _ = try strict_pull.next();
    try std.testing.expectError(error.NonDeterministicEncoding, strict_pull.raw());

    // JSON: the text without the whitespace around it.
    const json = " [1, {\"a\": [2, 3]} , \"x\"] ";
    var json_pull = try zerde.json.pullReader(allocator, json, .{});
    defer json_pull.deinit();
    try std.testing.expect((try json_pull.next()).? == .array_begin);
    try std.testing.expectEqualStrings("1", try json_pull.raw());
    try std.testing.expect((try json_pull.next()).? == .map_begin);
    try std.testing.expectError(error.UnexpectedType, json_pull.raw());
    _ = try json_pull.next();
    try std.testing.expectEqualStrings("[2, 3]", try json_pull.raw());
    _ = try json_pull.next();
    try std.testing.expectEqualStrings("\"x\"", try json_pull.raw());
    try std.testing.expectError(error.UnexpectedType, json_pull.raw());
    try json_pull.finish();
    var bad = try zerde.json.pullReader(allocator, "[1,", .{});
    defer bad.deinit();
    _ = try bad.next();
    _ = try bad.raw();
    try std.testing.expectError(error.UnexpectedEndOfInput, bad.raw());
}

test "a decode hook can keep the span it consumed" {
    const Framed2 = struct {
        span: []const u8,

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            return .{ .span = try gpa.dupe(u8, try reader.raw()) };
        }

        pub fn zerdeFree(self: @This(), gpa: std.mem.Allocator) void {
            gpa.free(self.span);
        }
    };
    const Holder = struct { a: Framed2, b: u8 };
    const cbor = try zerde.cbor.parseSlice(Holder, allocator, &.{ 0xa2, 0x61, 'a', 0x82, 0x01, 0x02, 0x61, 'b', 0x07 });
    defer zerde.free(allocator, cbor);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x01, 0x02 }, cbor.a.span);
    const json = try zerde.json.parseSlice(Holder, allocator, "{\"a\": {\"x\": [1, 2] }, \"b\": 7}");
    defer zerde.free(allocator, json);
    try std.testing.expectEqualStrings("{\"x\": [1, 2] }", json.a.span);
}

const Profiled = struct {
    id: u8,
    meta: zerde.cbor.Raw,
    maybe: ?zerde.cbor.Raw = null,
    all: []const zerde.cbor.Raw = &.{},

    pub const serde = .{ .fields = .{
        .meta = .{ .validate = checkMetaCbor },
        .maybe = .{ .validate = checkMetaCbor },
        .all = .{ .elem = .{ .validate = checkMetaCbor } },
    } };
};

const ProfiledJson = struct {
    id: u8,
    meta: zerde.json.Raw,
    pub const serde = .{ .fields = .{ .meta = .{ .validate = checkMetaJson } } };
};

test "a validator checks a kept item after the read has, and its error is the read's" {
    // {"id": 1, "meta": {"k": 1, "l": [2.5, "x"]}}
    const good = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'm', 'e', 't', 'a', 0xa2, 0x61, 'k', 0x01, 0x61, 'l', 0x82, 0xf9, 0x41, 0x40, 0x61, 'x' };
    const parsed = try zerde.cbor.parseSlice(Profiled, allocator, &good);
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqual(@as(u8, 1), parsed.id);
    const aliased = try zerde.cbor.parseSliceAliasedWith(Profiled, allocator, &good, .{}, .{});
    try std.testing.expectEqualSlices(u8, parsed.meta.bytes, aliased.meta.bytes);

    const head = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'm', 'e', 't', 'a' };
    const cases = [_]struct { meta: []const u8, err: anyerror }{
        .{ .meta = &.{ 0xa1, 0x01, 0x01 }, .err = error.BadMeta }, // an integer key
        .{ .meta = &.{ 0xa1, 0x61, 'k', 0xa0 }, .err = error.BadMeta }, // a map value
        .{ .meta = &.{ 0xa1, 0x61, 'k', 0x81, 0x81, 0x01 }, .err = error.BadMeta }, // an array in an array
        .{ .meta = &.{ 0xa1, 0x61, 'k', 0xf9, 0x7e, 0x00 }, .err = error.BadMeta }, // NaN
        .{ .meta = &.{0x01}, .err = error.BadMeta }, // not a map
        .{ .meta = &.{ 0xa1, 0x61, 'k', 0x1b }, .err = error.UnexpectedEndOfInput }, // the read's own error comes first
    };
    for (cases) |case| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &head);
        try input.appendSlice(allocator, case.meta);
        // The owned copy of a refused item is not leaked: the testing allocator checks.
        try std.testing.expectError(case.err, zerde.cbor.parseSlice(Profiled, allocator, input.items));
        try std.testing.expectError(case.err, zerde.cbor.parseSliceAliasedWith(Profiled, allocator, input.items, .{}, .{}));
    }

    // In an optional and in the elements of an array.
    const with_maybe = [_]u8{0xa3} ++ head[1..].* ++ [_]u8{ 0xa0, 0x65, 'm', 'a', 'y', 'b', 'e', 0xa1, 0x01, 0x01 };
    try std.testing.expectError(error.BadMeta, zerde.cbor.parseSlice(Profiled, allocator, &with_maybe));
    const with_all = [_]u8{0xa3} ++ head[1..].* ++ [_]u8{ 0xa0, 0x63, 'a', 'l', 'l', 0x82, 0xa0, 0xa1, 0x01, 0x01 };
    try std.testing.expectError(error.BadMeta, zerde.cbor.parseSlice(Profiled, allocator, &with_all));
    const all_ok = [_]u8{0xa3} ++ head[1..].* ++ [_]u8{ 0xa0, 0x63, 'a', 'l', 'l', 0x82, 0xa0, 0xa1, 0x61, 'a', 0x01 };
    const ok = try zerde.cbor.parseSlice(Profiled, allocator, &all_ok);
    defer zerde.free(allocator, ok);
    try std.testing.expectEqual(@as(usize, 2), ok.all.len);

    // JSON.
    const j = try zerde.json.parseSlice(ProfiledJson, allocator, "{\"id\":1,\"meta\":{\"k\":1,\"l\":[2.5,\"x\"]}}");
    defer zerde.free(allocator, j);
    try std.testing.expectError(error.BadMeta, zerde.json.parseSlice(ProfiledJson, allocator, "{\"id\":1,\"meta\":{\"k\":{}}}"));
    try std.testing.expectError(error.BadMeta, zerde.json.parseSlice(ProfiledJson, allocator, "{\"id\":1,\"meta\":[1]}"));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.json.parseSlice(ProfiledJson, allocator, "{\"id\":1,\"meta\":{\"k\":"));
}

// ---- max_container_bytes, the bound of what an event-fed writer buffers --------------------------------------------

/// `{"a": text, "b": [1, 2, 3], "c": {"d": true}, "e": text as bytes}` as events into a value writer of `Format` with `cfg`; the output length.
fn scriptedMap(comptime Format: type, limit: usize, text: []const u8, allocator_in: std.mem.Allocator) !usize {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = Format.valueWriter(allocator_in, &out.writer, if (Format == zerde.json) .{ .bytes = .string } else .{});
    defer writer.deinit();
    writer.max_container_bytes = limit;
    try writer.beginMap();
    try writer.writeText("a");
    try writer.writeText(text);
    try writer.writeText("b");
    try writer.beginArray();
    for (1..4) |number| try writer.writeInt(number);
    try writer.endArray();
    try writer.writeText("c");
    try writer.beginMap();
    try writer.writeText("d");
    try writer.writeBool(true);
    try writer.endMap();
    try writer.writeText("e");
    try writer.writeBytes(text);
    try writer.endMap();
    try writer.finish();
    return out.written().len;
}

test "max_container_bytes is an error before an allocation, in the JSON and the CBOR value writer" {
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const unbounded = try scriptedMap(Format, std.math.maxInt(usize), "xxxx", allocator);
        // The smallest limit that passes is at most the output plus what each item is counted over by (a byte or eight);
        // one that is much smaller is refused, and the limit never makes a different output.
        var smallest: usize = 0;
        while (true) : (smallest += 1) {
            if (scriptedMap(Format, smallest, "xxxx", allocator)) |length| {
                try std.testing.expectEqual(unbounded, length);
                break;
            } else |err| try std.testing.expectEqual(error.ContainerTooLarge, err);
        }
        try std.testing.expect(smallest <= unbounded + 40);
        try std.testing.expect(smallest + 40 >= unbounded);
        // Every larger limit passes too.
        _ = try scriptedMap(Format, smallest + 1, "xxxx", allocator);
        _ = try scriptedMap(Format, std.math.maxInt(usize), "xxxx", allocator);
        // Text that is mostly escapes costs what it takes escaped.
        const quotes: [60]u8 = @splat('"');
        const loud = try scriptedMap(Format, std.math.maxInt(usize), &quotes, allocator);
        var loud_smallest: usize = 0;
        while (std.meta.isError(scriptedMap(Format, loud_smallest, &quotes, allocator))) loud_smallest += 1;
        try std.testing.expect(loud_smallest + 40 >= loud);
        // A CBOR array that closes into a map around it, and a key, are counted too (a JSON array streams into the map).
        if (Format == zerde.cbor) {
            var sink: std.Io.Writer.Allocating = .init(allocator);
            defer sink.deinit();
            var w = Format.valueWriter(allocator, &sink.writer, .{});
            defer w.deinit();
            w.max_container_bytes = 40;
            try w.beginMap();
            try w.writeText("k");
            try w.beginArray();
            for (0..2) |_| try w.writeText("some text here");
            try std.testing.expectError(error.ContainerTooLarge, w.endArray());
        }
        // A text of a megabyte in a container of 100 bytes is refused before its bytes are copied: nothing near it is allocated.
        const huge = try allocator.alloc(u8, 1 << 20);
        defer allocator.free(huge);
        @memset(huge, 'x');
        var counting = std.testing.FailingAllocator.init(allocator, .{});
        try std.testing.expectError(error.ContainerTooLarge, scriptedMap(Format, 100, huge, counting.allocator()));
        try std.testing.expect(counting.allocated_bytes < 4096);
        {
            var sink: std.Io.Writer.Allocating = .init(allocator);
            defer sink.deinit();
            var w = Format.valueWriter(allocator, &sink.writer, .{});
            defer w.deinit();
            w.max_container_bytes = 100;
            try w.beginMap();
            try std.testing.expectError(error.ContainerTooLarge, w.writeText(huge));
        }
        // At the top level there is no container: output goes to the writer, and the limit does not count it.
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var top = Format.valueWriter(allocator, &out.writer, .{ .max_container_bytes = 10 });
        defer top.deinit();
        try top.writeText(huge[0..4096]);
        try std.testing.expect(out.written().len > 4096);
    }
}

test "max_container_bytes counts base64 bytes as the characters they become" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var w = zerde.json.valueWriter(allocator, &out.writer, .{ .bytes = zerde.BytesEncoding.base64, .max_container_bytes = 40 });
    defer w.deinit();
    try w.beginMap();
    try w.writeText("k");
    try std.testing.expectError(error.ContainerTooLarge, w.writeBytes("0123456789012345678901234"));
}

test "max_container_bytes counts what a nested container hands to the one around it when it closes" {
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        // The inner map is small enough alone and too large once it joins the outer one.
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var w = Format.valueWriter(allocator, &out.writer, .{ .max_container_bytes = 40 });
        defer w.deinit();
        try w.beginMap();
        try w.writeText("outer-key-one");
        try w.beginMap();
        try w.writeText("inner");
        try w.writeText("value-of-some-size");
        try std.testing.expectError(error.ContainerTooLarge, w.endMap());
    }
}
