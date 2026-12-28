//! The keys of a CBOR map: their order, repeated keys, and a struct declared in the order of its keys.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const chunk_read = support.chunk_read;
const readInChunks = support.readInChunks;
const expectCborBytes = support.expectCborBytes;
const cborRoundTrip = support.cborRoundTrip;
const expectCborError = support.expectCborError;
const expectJsonError = support.expectJsonError;
const Probe = support.Probe;
const Name = support.Name;
const Keyed = support.Keyed;
const Level = support.Level;
const expectStrict = support.expectStrict;
const WithExtrasJson = support.WithExtrasJson;
const wire = support.wire;
const Region = support.Region;

// ---- deterministic key order for integer and mixed keys --------------------------------------

test "deterministic CBOR sorts integer and text keys by their encoded bytes" {
    const value = Keyed{ .f = 6, .e = 5, .d = 4, .c = 3, .b = 2, .a = 1 };
    // 1, 24, 256, -1, "a", "bb": the order of the encoded keys, not numeric order (-1 would come first).
    try expectCborBytes(&.{
        0xa6,
        0x01,
        0x01,
        0x18,
        0x18,
        0x03,
        0x19,
        0x01,
        0x00,
        0x04,
        0x20,
        0x02,
        0x61,
        'a',
        0x05,
        0x62,
        'b',
        'b',
        0x06,
    }, value, .{}, .{ .deterministic = true });
}

test "integer-key structs round-trip and read in any key order" {
    const value = Keyed{ .f = 6, .e = 5, .d = 4, .c = 3, .b = 2, .a = 1 };
    try cborRoundTrip(Keyed, value, .{});

    // The same map written in reverse, with a non-minimal key head, and an unknown integer key.
    const shuffled = [_]u8{
        0xa7,
        0x62,
        'b',
        'b',
        0x06,
        0x61,
        'a',
        0x05,
        0x19,
        0x01,
        0x00,
        0x04,
        0x18,
        0x18,
        0x03,
        0x20,
        0x02,
        0x18, 0x63, 0x09, // key 99: unknown
        0x19, 0x00, 0x01, 0x01, // key 1, in three bytes
    };
    const decoded = try zerde.cbor.parseSlice(Keyed, allocator, &shuffled);
    try std.testing.expectEqualDeep(value, decoded);
}

test "a repeated integer key is refused, whatever its spelling" {
    const Plain = struct {
        a: u8,
        pub const serde = .{ .fields = .{ .a = .{ .key = 1 } } };
    };
    try expectCborError(Plain, error.DuplicateField, &.{ 0xa2, 0x01, 0x01, 0x18, 0x01, 0x02 });
    try expectCborError(Plain, error.DuplicateField, &.{ 0xa3, 0x02, 0x00, 0x02, 0x00, 0x01, 0x01 }); // an unknown key twice
}

test "mixed keys of every order sort the same however they are declared" {
    const Forward = struct {
        a: u8,
        b: u8,
        pub const serde = .{ .fields = .{ .a = .{ .key = -2 }, .b = .{ .key = 2 } } };
    };
    const Backward = struct {
        b: u8,
        a: u8,
        pub const serde = .{ .fields = .{ .a = .{ .key = -2 }, .b = .{ .key = 2 } } };
    };
    var forward = try writeCbor(Forward{ .a = 1, .b = 2 }, .{}, .{ .deterministic = true });
    defer forward.deinit();
    var backward = try writeCbor(Backward{ .b = 2, .a = 1 }, .{}, .{ .deterministic = true });
    defer backward.deinit();
    try std.testing.expectEqualSlices(u8, forward.written(), backward.written());
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x02, 0x02, 0x21, 0x01 }, forward.written());
}

test "cbor serialize writes the default encoding, and deterministic sorts with definite lengths" {
    const Pair = struct { b: u8, a: u8 };
    const value: Pair = .{ .b = 1, .a = 2 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.cbor.serialize(&out.writer, value);
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 'b', 0x01, 0x61, 'a', 0x02, 0xff }, out.written());
    out.clearRetainingCapacity();
    try zerde.serialize(zerde.cbor, &out.writer, value);
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 'b', 0x01, 0x61, 'a', 0x02, 0xff }, out.written());
    try expectCborBytes(&.{ 0xa2, 0x61, 'a', 0x02, 0x61, 'b', 0x01 }, value, .{}, .{ .deterministic = true });
}

// ---- duplicate map keys ----------------------------------------------------------------------------

test "CBOR refuses a map with a repeated key, known or not" {
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 }); // a known field
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x01, 0x61, 'x', 0x02 }); // an unknown field
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x01, 0x78, 0x01, 'x', 0x02 }); // a key with a longer head
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x01, 0x7f, 0x61, 'x', 0xff, 0x02 }); // a chunked key
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x01, 0x01, 0x18, 0x01, 0x02 }); // an integer key
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x20, 0x01, 0x20, 0x02 }); // a negative integer key
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x41, 'x', 0x01, 0x41, 'x', 0x02 }); // a byte-string key
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf9, 0x3c, 0x00, 0x01, 0xfa, 0x3f, 0x80, 0x00, 0x00, 0x02 }); // 1.0 in two widths
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf5, 0x01, 0xf5, 0x02 }); // true twice
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0x01, 0x00, 0x81, 0x01, 0x01 }); // an array key
    try expectCborError(Probe, error.DuplicateField, &.{ 0xbf, 0x61, 'x', 0x01, 0x61, 'x', 0x02, 0xff }); // in an indefinite map
}

test "CBOR refuses a repeated key inside a value it skips" {
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x01, 0x00, 0x01, 0x01 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0x81, 0xa2, 0x61, 'k', 0x00, 0x61, 'k', 0x01 });
    // Inside a key that is itself a map.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0xa2, 0x01, 0x00, 0x01, 0x01, 0x00 });
}

test "a dynamic value refuses a repeated key as well" {
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.cbor, allocator, &.{ 0xa2, 0x61, 'x', 0x01, 0x61, 'x', 0x02 }));
}

test "keys of different types are different keys" {
    // "x" and h'78'; 1 and 1.0; 1 and "1"; true and 1.
    const inputs = [_][]const u8{
        &.{ 0xa2, 0x61, 'x', 0x01, 0x41, 'x', 0x02 },
        &.{ 0xa2, 0x01, 0x01, 0xf9, 0x3c, 0x00, 0x02 },
        &.{ 0xa2, 0x01, 0x01, 0x61, '1', 0x02 },
        &.{ 0xa2, 0xf5, 0x01, 0x01, 0x02 },
        &.{ 0xa2, 0x00, 0x01, 0x20, 0x02 }, // 0 and -1
    };
    for (inputs) |input| _ = try zerde.cbor.parseSlice(Probe, allocator, input);
}

test "a large map of distinct unknown keys is read" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xb9, 0x01, 0x00 }); // 256 pairs
    for (0..256) |key| {
        try input.appendSlice(allocator, &.{ 0x19, @intCast(key >> 8), @intCast(key & 0xff), 0x00 });
    }
    const probe = try zerde.cbor.parseSlice(Probe, allocator, input.items);
    try std.testing.expectEqual(@as(?u8, null), probe.a);
    // One repeat among them is found.
    input.items[input.items.len - 4 - 1 - 2 + 3] = 0x00;
    input.items[input.items.len - 3] = 0x00;
    input.items[input.items.len - 2] = 0x07;
    try std.testing.expectError(error.DuplicateField, zerde.cbor.parseSlice(Probe, allocator, input.items));
}

test "JSON refuses a repeated member, declared or not, at any depth" {
    const refused = [_][]const u8{
        "{\"a\":1,\"a\":2}",
        "{\"x\":1,\"x\":2,\"a\":3}",
        "{\"x\":1,\"\\u0078\":2}",
        "{\"x\":{\"k\":1,\"k\":2}}",
        "{\"x\":[{\"k\":1},{\"k\":2,\"k\":3}]}",
    };
    for (refused) |input| try expectJsonError(Probe, error.DuplicateField, input);
    // The same name in two objects is no repeat.
    const probe = try zerde.json.parseSlice(Probe, allocator, "{\"x\":{\"k\":1},\"y\":{\"k\":2},\"a\":3}");
    try std.testing.expectEqual(@as(?u8, 3), probe.a);
    // Extras see the repeat too.
    try expectJsonError(WithExtrasJson, error.DuplicateField, "{\"id\":1,\"name\":\"n\",\"x\":1,\"x\":2}");
}

test "an untyped read and the pull reader refuse a repeated member in every format that has maps" {
    for ([_][]const u8{ "{\"a\":1,\"a\":2}", "[{\"a\":1,\"\\u0061\":2}]" }) |input| {
        try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.json, allocator, input));
    }
    var nested = try zerde.value.parseSlice(zerde.json, allocator, "{\"a\":{\"a\":1},\"b\":{\"a\":2}}");
    nested.deinit(allocator);
    var pull = try zerde.json.pullReader(allocator, "{\"a\":1,\"a\":2}", .{});
    defer pull.deinit();
    const failure = while (true) {
        const event = pull.next() catch |err| break err;
        if (event == null) return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(error.DuplicateField, failure);

    const msgpack = [_]u8{ 0x82, 0xa1, 'x', 0x01, 0xa1, 'x', 0x02 };
    try std.testing.expectError(error.DuplicateField, zerde.msgpack.parseSlice(Probe, allocator, &msgpack));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.msgpack, allocator, &msgpack));
    const bson = [_]u8{ 0x13, 0, 0, 0, 0x10, 'x', 0, 1, 0, 0, 0, 0x10, 'x', 0, 2, 0, 0, 0, 0 };
    try std.testing.expectError(error.DuplicateField, zerde.bson.parseSlice(Probe, allocator, &bson));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.bson, allocator, &bson));
    // TOML and YAML refuse a repeat as they build a table; ZON's own parser refuses it.
    try std.testing.expectError(error.DuplicateField, zerde.parseSlice(zerde.toml, Probe, allocator, "x = 1\nx = 2\n"));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.toml, allocator, "x = 1\nx = 2\n"));
    try std.testing.expectError(error.DuplicateField, zerde.parseSlice(zerde.yaml, Probe, allocator, "x: 1\nx: 2\n"));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.yaml, allocator, "x: 1\nx: 2\n"));
    try std.testing.expectError(error.ParseZon, zerde.parseSlice(zerde.zon, Probe, allocator, ".{ .x = 1, .x = 2 }"));
    try std.testing.expectError(error.ParseZon, zerde.value.parseSlice(zerde.zon, allocator, ".{ .x = 1, .x = 2 }"));
}

test "a struct that denies unknown members refuses the first one without recording it" {
    const Strict = struct {
        a: ?u8 = null,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const none = std.testing.failing_allocator;
    try std.testing.expectError(error.UnknownField, zerde.json.parseSlice(Strict, none, "{\"x\":1,\"x\":2}"));
    try std.testing.expectError(error.UnknownField, zerde.msgpack.parseSlice(Strict, none, &.{ 0x82, 0xa1, 'x', 0x01, 0xa1, 'x', 0x02 }));
}

/// A BSON document `{x: <sub>}`, `sub` a document's bytes.
fn bsonWith(sub: []const u8) ![]u8 {
    const total = 4 + 3 + sub.len + 1;
    const out = try allocator.alloc(u8, total);
    std.mem.writeInt(u32, out[0..4], @intCast(total), .little);
    @memcpy(out[4..7], &[_]u8{ 0x03, 'x', 0 });
    @memcpy(out[7..][0..sub.len], sub);
    out[total - 1] = 0;
    return out;
}

test "MessagePack and BSON check a value they skip: a repeated key at any depth, the nesting, and BSON's terminator" {
    const msgpack_repeat = [_]u8{ 0x81, 0xa1, 'x', 0x82, 0xa1, 'k', 0x01, 0xa1, 'k', 0x02 };
    try std.testing.expectError(error.DuplicateField, zerde.msgpack.parseSlice(Probe, allocator, &msgpack_repeat));
    const msgpack_distinct = [_]u8{ 0x81, 0xa1, 'x', 0x82, 0xa1, 'k', 0x01, 0xa1, 'j', 0x02 };
    _ = try zerde.msgpack.parseSlice(Probe, allocator, &msgpack_distinct);
    // Each skipped map's keys are its own: the same key in two of them is no repeat.
    _ = try zerde.msgpack.parseSlice(Probe, allocator, &.{ 0x82, 0xa1, 'x', 0x81, 0xa1, 'k', 0x01, 0xa1, 'y', 0x81, 0xa1, 'k', 0x02 });
    // A key that is not text is compared as its encoding, and is never the text of the same bytes.
    _ = try zerde.msgpack.parseSlice(Probe, allocator, &.{ 0x81, 0xa1, 'x', 0x82, 0x01, 0x01, 0xa1, 0x01, 0x02 });
    try std.testing.expectError(error.DuplicateField, zerde.msgpack.parseSlice(Probe, allocator, &.{ 0x81, 0xa1, 'x', 0x82, 0x01, 0x01, 0x01, 0x02 }));
    var deep: [3 + 200 + 1]u8 = undefined;
    @memcpy(deep[0..3], &[_]u8{ 0x81, 0xa1, 'x' });
    @memset(deep[3..203], 0x91);
    deep[203] = 0x01;
    try std.testing.expectError(error.MsgpackNestingTooDeep, zerde.msgpack.parseSlice(Probe, allocator, &deep));
    // And 200 maps, each the value of the one key `k` of the one around it.
    var deep_maps: [3 + 3 * 200 + 1]u8 = undefined;
    @memcpy(deep_maps[0..3], &[_]u8{ 0x81, 0xa1, 'x' });
    for (0..200) |level| @memcpy(deep_maps[3 + 3 * level ..][0..3], &[_]u8{ 0x81, 0xa1, 'k' });
    deep_maps[deep_maps.len - 1] = 0x01;
    try std.testing.expectError(error.MsgpackNestingTooDeep, zerde.msgpack.parseSlice(Probe, allocator, &deep_maps));

    const repeat_sub = [_]u8{ 0x13, 0, 0, 0, 0x10, 'k', 0, 1, 0, 0, 0, 0x10, 'k', 0, 2, 0, 0, 0, 0 };
    const bson_repeat = try bsonWith(&repeat_sub);
    defer allocator.free(bson_repeat);
    try std.testing.expectError(error.DuplicateField, zerde.bson.parseSlice(Probe, allocator, bson_repeat));
    var distinct_sub = repeat_sub;
    distinct_sub[12] = 'j';
    const bson_distinct = try bsonWith(&distinct_sub);
    defer allocator.free(bson_distinct);
    _ = try zerde.bson.parseSlice(Probe, allocator, bson_distinct);
    const siblings = [_]u8{ 0x23, 0, 0, 0, 0x03, 'x', 0, 0x0c, 0, 0, 0, 0x10, 'k', 0, 1, 0, 0, 0, 0, 0x03, 'y', 0, 0x0c, 0, 0, 0, 0x10, 'k', 0, 2, 0, 0, 0, 0, 0 };
    _ = try zerde.bson.parseSlice(Probe, allocator, &siblings);
    var unterminated = distinct_sub;
    unterminated[unterminated.len - 1] = 0x01;
    const bson_unterminated = try bsonWith(&unterminated);
    defer allocator.free(bson_unterminated);
    try std.testing.expectError(error.InvalidDocumentTerminator, zerde.bson.parseSlice(Probe, allocator, bson_unterminated));

    // Every element type BSON defines is stepped over inside a skipped document, the typed reader's or not; a type byte
    // BSON does not define is refused.
    const elements = [_]u8{
        0x07, 'o', 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, // ObjectId
        0x09, 'd', 0, 1, 0, 0, 0, 0, 0, 0, 0, // UTC datetime
        0x0B, 'r', 0, 'a', 0, 'i', 0, // regular expression
        0x0C, 'p', 0, 2, 0, 0, 0, 'c', 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, // DBPointer
        0x0D, 'j', 0, 2, 0, 0, 0, 'f', 0, // JavaScript code
        0x0E, 's', 0, 2, 0, 0, 0, 's', 0, // symbol
        0x0F, 'w', 0, 15, 0, 0, 0, 2, 0, 0, 0, 'f', 0, 5, 0, 0, 0, 0, // code with scope
        0x11, 't', 0, 1, 0, 0, 0, 0, 0, 0, 0, // timestamp
        0x13, 'm', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40, // decimal128
        0x06, 'u', 0, // undefined
        0xFF, 'n', 0, // min key
        0x7F, 'X', 0, // max key
    };
    var all_types: [4 + elements.len + 1]u8 = undefined;
    std.mem.writeInt(u32, all_types[0..4], all_types.len, .little);
    @memcpy(all_types[4..][0..elements.len], &elements);
    all_types[all_types.len - 1] = 0;
    const bson_all = try bsonWith(&all_types);
    defer allocator.free(bson_all);
    _ = try zerde.bson.parseSlice(Probe, allocator, bson_all);
    const undefined_type = [_]u8{ 8, 0, 0, 0, 0x42, 'q', 0, 0 };
    const bson_undefined_type = try bsonWith(&undefined_type);
    defer allocator.free(bson_undefined_type);
    try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(Probe, allocator, bson_undefined_type));
    // A code-with-scope length that is not what its code and scope take.
    const long_scope = [_]u8{ 23, 0, 0, 0, 0x0F, 'w', 0, 16, 0, 0, 0, 2, 0, 0, 0, 'f', 0, 5, 0, 0, 0, 0, 0 };
    const bson_long_scope = try bsonWith(&long_scope);
    defer allocator.free(bson_long_scope);
    try std.testing.expectError(error.InvalidDocumentLength, zerde.bson.parseSlice(Probe, allocator, bson_long_scope));

    // 200 documents, each the one member `d` of the one around it.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(allocator);
    try nested.appendSlice(allocator, &.{ 5, 0, 0, 0, 0 });
    for (0..199) |_| {
        const total: u32 = @intCast(4 + 3 + nested.items.len + 1);
        var head: [7]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], total, .little);
        @memcpy(head[4..7], &[_]u8{ 0x03, 'd', 0 });
        try nested.insertSlice(allocator, 0, &head);
        try nested.append(allocator, 0);
    }
    const bson_deep = try bsonWith(nested.items);
    defer allocator.free(bson_deep);
    try std.testing.expectError(error.BsonNestingTooDeep, zerde.bson.parseSlice(Probe, allocator, bson_deep));
}

const JsonMetaBox = struct { meta: zerde.json.Raw };

test "a json.Raw refuses a member that an object of its item names twice, at any depth and however it is spelled" {
    const refused = [_][]const u8{
        "{\"meta\":{\"a\":1,\"a\":2}}",
        "{\"meta\":{\"a\":{\"b\":1},\"c\":{\"d\":[{\"e\":1,\"f\":2,\"e\":3}]}}}",
        "{\"meta\":[1,{\"k\":{},\"k\":{}}]}",
        "{\"meta\":{\"\":1,\"\":2}}",
        // The same text spelled differently: an escape of a plain letter, of a control character, of a code point and a surrogate pair.
        "{\"meta\":{\"a\":1,\"\\u0061\":2}}",
        "{\"meta\":{\"\\n\":1,\"\\u000a\":2}}",
        "{\"meta\":{\"\\/\":1,\"/\":2}}",
        "{\"meta\":{\"caf\\u00e9\":1,\"caf\xc3\xa9\":2}}",
        "{\"meta\":{\"\\ud83d\\ude00\":1,\"\xf0\x9f\x98\x80\":2}}",
        "{\"meta\":{\"x\\ud83d\\ude00y\":1,\"x\\uD83D\\uDE00y\":2}}",
        // Not neighbours in the input.
        "{\"meta\":{\"a\":1,\"b\":2,\"c\":3,\"\\u0061\":4}}",
    };
    for (refused) |input| try expectJsonError(JsonMetaBox, error.DuplicateField, input);

    // The same names in different objects, names that only share a prefix or differ in case, and names that decode to different text
    // however they are spelled, are taken, and the item is the text it was read from.
    const taken = [_][]const u8{
        "{\"a\":{\"a\":1},\"b\":{\"a\":1}}",
        "{\"a\":1,\"aa\":2,\"A\":3,\"b\":{\"a\":1,\"aa\":{\"a\":0}}}",
        "[{\"a\":1},{\"a\":2}]",
        "{\"ab\":1,\"a\\u0062c\":2,\"\\u0061b\\u0063\\u0064\":3}",
        "{\"\\ud83d\\ude00\":1,\"\\ud83d\\ude01\":2,\"\xf0\x9f\x98\x80\xf0\x9f\x98\x80\":3}",
        "{\"\\n\":1,\"\\\\n\":2,\"n\":3}",
    };
    for (taken) |item| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.print(allocator, "{{\"meta\":{s}}}", .{item});
        const parsed = try zerde.json.parseSlice(JsonMetaBox, allocator, text.items);
        defer allocator.free(parsed.meta.bytes);
        try std.testing.expectEqualStrings(item, parsed.meta.bytes);
    }
    // A repeat after an item that had none is found: the names of the first item do not take part.
    try expectJsonError(struct { first: zerde.json.Raw, second: zerde.json.Raw }, error.DuplicateField, "{\"first\":{\"a\":1},\"second\":{\"a\":1,\"a\":1}}");
    // The pull reader's `raw` is the same read.
    var pull = try zerde.json.pullReader(allocator, "{\"a\":1,\"\\u0061\":2}", .{});
    defer pull.deinit();
    try std.testing.expectError(error.DuplicateField, pull.raw());
}

test "an enum's number tag takes a whole number in JSON, and a float in no other format" {
    const Role = enum(u8) { captain = 1, doctor = 2 };
    try expectCborError(Role, error.UnexpectedType, &.{ 0xf9, 0x3c, 0x00 });
    try std.testing.expectEqual(Role.captain, try zerde.json.parseSlice(Role, allocator, "1.0"));
    try std.testing.expectEqual(Role.doctor, try zerde.json.parseSlice(Role, allocator, "2e0"));
    try expectJsonError(Role, error.UnexpectedType, "1.5");
    // A tag beyond 128 bits is read as an `i128` integer field is: out of range, not a malformed number.
    try expectJsonError(Role, error.IntegerOverflow, "340282366920938463463374607431768211456");
    var packed_tag: std.Io.Writer.Allocating = .init(allocator);
    defer packed_tag.deinit();
    try zerde.msgpack.serialize(&packed_tag.writer, @as(f64, 1.0));
    try std.testing.expectError(error.UnexpectedType, zerde.msgpack.parseSlice(Role, allocator, packed_tag.written()));
    const role = try zerde.cbor.parseSlice(Role, allocator, &.{0x02});
    try std.testing.expectEqual(Role.doctor, role);
}

test "a strict read takes an enum only in the form its writer writes" {
    const Kind = enum { alpha, beta };
    const S = struct {
        kind: Kind,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const number = [_]u8{ 0xa1, 0x64, 'k', 'i', 'n', 'd', 0x01 };
    const name = [_]u8{ 0xa1, 0x64, 'k', 'i', 'n', 'd', 0x64, 'b', 'e', 't', 'a' };
    // The writer writes the name, so the number is not the deterministic encoding.
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(S, allocator, &number, .{}, strict));
    try std.testing.expectEqual(Kind.beta, (try zerde.cbor.parseSlice(S, allocator, &number)).kind);
    try std.testing.expectEqual(Kind.beta, (try zerde.cbor.parseSliceWith(S, allocator, &name, .{}, strict)).kind);

    // The resumable read refuses it too, however the input is cut.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (0..number.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        try std.testing.expectError(error.NonDeterministicEncoding, readInChunks(S, .{}, chunk_read, arena_state.allocator(), &number, &.{cut}));
    }

    // An enum written as its number reads its number under strict.
    const Holder = struct {
        level: Level,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const high = [_]u8{ 0xa1, 0x65, 'l', 'e', 'v', 'e', 'l', 0x09 };
    try std.testing.expectEqual(Level.high, (try zerde.cbor.parseSliceWith(Holder, allocator, &high, .{}, strict)).level);
    try std.testing.expectEqual(Level.high, (try readInChunks(Holder, .{}, chunk_read, arena_state.allocator(), &high, &.{})).level);
}

test "MessagePack and BSON refuse text for a byte field" {
    const TextTag = struct { tag: []const u8 };
    const FixedTag = struct { tag: [2]u8 };
    const BlobTag = struct { tag: zerde.ByteString };

    inline for (.{ zerde.msgpack, zerde.bson }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, TextTag{ .tag = "hi" });
        try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(Format, FixedTag, allocator, out.written()));
        try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(Format, BlobTag, allocator, out.written()));
    }
}

test "MessagePack refuses a finite double too large for a narrower float" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.msgpack.serialize(&out.writer, @as(f64, 1e300));
    try std.testing.expectError(error.FloatOutOfRange, zerde.msgpack.parseSlice(f32, allocator, out.written()));
    try std.testing.expectEqual(@as(f64, 1e300), try zerde.msgpack.parseSlice(f64, allocator, out.written()));
}

test "JSON strings are UTF-8 before the first escape and between escapes" {
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"\xff\\n\"}");
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"\\n\xff\\n\"}");
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"\\n\\n\xff\"}");
}

test "equal keys in different maps are not repeats" {
    // "k" in two sibling maps and again one level down, all in skipped values.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{
        0xa3,
        0x61,
        'x',
        0xa1,
        0x61,
        'k',
        0x01,
        0x61,
        'y',
        0xa1,
        0x61,
        'k',
        0x02,
        0x61,
        'z',
        0xa1,
        0x61,
        'k',
        0xa1,
        0x61,
        'k',
        0x03,
    });
    // The same through a chunked key, which is copied aside while its map is open.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{
        0xa2,
        0x61,
        'x',
        0xa1,
        0x7f,
        0x61,
        'k',
        0xff,
        0x01,
        0x61,
        'y',
        0xa1,
        0x7f,
        0x61,
        'k',
        0xff,
        0x02,
    });
}

test "length_first and bytewise differ once names differ in length" {
    const Names = struct { aa: u8, z: u8 };
    const value = Names{ .aa = 1, .z = 2 };
    // Length first: "z" (one byte) before "aa". Bytewise: "aa" before "z".
    try expectCborBytes(&.{ 0xbf, 0x61, 'z', 0x02, 0x62, 'a', 'a', 0x01, 0xff }, value, .{ .field_order = .length_first }, .{});
    try expectCborBytes(&.{ 0xbf, 0x62, 'a', 'a', 0x01, 0x61, 'z', 0x02, 0xff }, value, .{ .field_order = .bytewise }, .{});
    try expectCborBytes(&.{ 0xa2, 0x61, 'z', 0x02, 0x62, 'a', 'a', 0x01 }, value, .{}, .{ .deterministic = true });
}

test "a field override from the call site wins over the type's" {
    const Plain = struct { a: u8, b: ?u8 };
    // The call site gives `a` an integer key and `b` the nullable policy; the type says nothing.
    const cfg = .{ .omit_null_fields = true, .fields = .{ .a = .{ .key = 7 }, .b = .{ .optional = .nullable } } };
    try expectCborBytes(&.{ 0xa2, 0x07, 0x01, 0x61, 'b', 0xf6 }, Plain{ .a = 1, .b = null }, cfg, .{ .deterministic = true });
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Plain, allocator, &.{ 0xa1, 0x07, 0x01 }, cfg, .{}));

    // Over a type that sets its own key and policy.
    const Typed = struct {
        a: u8,
        b: ?u8,
        pub const serde = .{ .fields = .{ .a = .{ .key = 1 }, .b = .{ .optional = .absent } } };
    };
    try expectCborBytes(&.{ 0xa2, 0x07, 0x01, 0x61, 'b', 0xf6 }, Typed{ .a = 1, .b = null }, cfg, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xa1, 0x01, 0x01 }, Typed{ .a = 1, .b = null }, .{ .omit_null_fields = true }, .{ .deterministic = true });
}

test "a dynamic value reads a CBOR byte string as bytes" {
    var value = try zerde.value.parseSlice(zerde.cbor, allocator, &.{ 0x82, 0x42, 'h', 'i', 0x62, 'h', 'i' });
    defer value.deinit(allocator);
    try std.testing.expectEqualSlices(u8, "hi", value.array[0].bytes.bytes);
    try std.testing.expectEqualSlices(u8, "hi", value.array[1].string.bytes);
}

test "float keys are equal by RFC 8949 section 5.6.1" {
    // 0.0 and -0.0 are the same key, in any widths.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x80, 0x00, 0x00 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xfb, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x00 });
    // NaNs are the same key when their significands match once widened, whatever the width or sign.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf9, 0x7e, 0x00, 0x00, 0xfa, 0x7f, 0xc0, 0x00, 0x00, 0x00 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xf9, 0x7e, 0x00, 0x00, 0xf9, 0xfe, 0x00, 0x00 });
    // With different payloads they are different keys.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xf9, 0x7e, 0x00, 0x00, 0xf9, 0x7e, 0x01, 0x00 });
    // Infinities of opposite sign differ, and so do 0.0 and 1.0.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xf9, 0x7c, 0x00, 0x00, 0xf9, 0xfc, 0x00, 0x00 });
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x3c, 0x00, 0x00 });
}

test "array, map and tag keys are equal by value, not by spelling" {
    // [1] three ways.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0x01, 0x00, 0x81, 0x18, 0x01, 0x00 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0x01, 0x00, 0x9f, 0x01, 0xff, 0x00 });
    // {1:1, 2:2} in two orders, one of them indefinite.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xa2, 0x01, 0x01, 0x02, 0x02, 0x00, 0xbf, 0x02, 0x02, 0x01, 0x01, 0xff, 0x00 });
    // A float zero inside a key, and a tagged key spelled two ways.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0xf9, 0x00, 0x00, 0x00, 0x81, 0xf9, 0x80, 0x00, 0x00 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0xc1, 0x01, 0x00, 0xc1, 0x18, 0x01, 0x00 });
    // A text key inside a key, chunked.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0x61, 'x', 0x00, 0x81, 0x7f, 0x61, 'x', 0xff, 0x00 });
    // Different values are different keys: [1] and [2], [1] and [1.0], a tagged and an untagged key.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x81, 0x01, 0x00, 0x81, 0x02, 0x00 });
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x81, 0x01, 0x00, 0x81, 0xf9, 0x3c, 0x00, 0x00 });
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xc1, 0x01, 0x00, 0x01, 0x00 });
    // Two maps that differ in one value.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xa1, 0x01, 0x01, 0x00, 0xa1, 0x01, 0x02, 0x00 });
}

test "composite keys keep their tag numbers and string lengths" {
    // Tag 1 and tag 2 around 1 are different keys.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0xc1, 0x01, 0x00, 0xc2, 0x01, 0x00 });
    // ["a", "bc"] and ["ab", "c"] hold the same bytes and are different keys.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x82, 0x61, 'a', 0x62, 'b', 'c', 0x00, 0x82, 0x62, 'a', 'b', 0x61, 'c', 0x00 });
}

// ---- a strict read finds a repeated key by its neighbour and keeps no record -------------------------------

const RawHolder = struct { r: zerde.cbor.Raw, a: ?u8 = null };

/// `{"r": <raw>}` read strict.
fn strictRaw(raw: []const u8) !RawHolder {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'r' });
    try input.appendSlice(allocator, raw);
    return zerde.cbor.parseSliceAliasedWith(RawHolder, allocator, input.items, .{}, strict);
}

test "a strict read allocates nothing to check keys: text, integer, byte and unknown keys, in a Raw and in a skipped value" {
    // {1: 0, "a": 1, "b": {1: 0, 2: 0, "k": 0}, "r": {-1: 0, h'61': 0}} in deterministic order.
    const input = [_]u8{ 0xa4, 0x01, 0x00, 0x61, 'a', 0x01, 0x61, 'b', 0xa3, 0x01, 0x00, 0x02, 0x00, 0x61, 'k', 0x00, 0x61, 'r', 0xa2, 0x20, 0x00, 0x41, 0x61, 0x00 };
    var none = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const got = try zerde.cbor.parseSliceAliasedWith(RawHolder, none.allocator(), &input, .{}, strict);
    try std.testing.expectEqual(@as(?u8, 1), got.a);
    try std.testing.expectEqualSlices(u8, input[18..], got.r.bytes);
    // The lenient read records the keys, which is what it spends the allocation on.
    var some = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, zerde.cbor.parseSliceAliasedWith(RawHolder, some.allocator(), &input, .{}, .{}));
}

test "a strict read refuses a repeated key as its neighbour, in every place a map is read" {
    // A key no field declares, a key in a skipped value, a key in a Raw, a dynamic value, a pull reader.
    try expectStrict(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x00, 0x61, 'x', 0x01 });
    try expectStrict(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'z', 0xa2, 0x01, 0x00, 0x01, 0x00 });
    try std.testing.expectError(error.DuplicateField, strictRaw(&.{ 0xa3, 0x61, 'x', 0x00, 0x61, 'y', 0x00, 0x61, 'y', 0x01 }));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSliceWith(zerde.cbor, allocator, &.{ 0xa2, 0x61, 'x', 0x00, 0x61, 'x', 0x01 }, strict));
    var pull = try zerde.cbor.pullReader(allocator, &.{ 0xa2, 0x61, 'x', 0x00, 0x61, 'x', 0x01 }, strict);
    defer pull.deinit();
    var failed = false;
    while (pull.next()) |event| {
        if (event == null) break;
    } else |err| {
        try std.testing.expectEqual(error.DuplicateField, err);
        failed = true;
    }
    try std.testing.expect(failed);
    // Different keys are fine, and equal keys in different maps are not repeats.
    _ = try strictRaw(&.{ 0xa2, 0x61, 'x', 0xa1, 0x61, 'k', 0x00, 0x61, 'y', 0xa1, 0x61, 'k', 0x00 });
}

test "a strict read keeps 0.0 and -0.0 one key though their encodings are not neighbours (RFC 8949 section 5.6.1)" {
    const zero = [_]u8{ 0xf9, 0x00, 0x00 };
    const small = [_]u8{ 0xf9, 0x00, 0x01 };
    const minus = [_]u8{ 0xf9, 0x80, 0x00 };
    // 0.0, the smallest subnormal and -0.0 sort in this order, so the zeros are not neighbours.
    const apart = [_]u8{0xa3} ++ zero ++ [_]u8{0x00} ++ small ++ [_]u8{0x00} ++ minus ++ [_]u8{0x00};
    try expectStrict(Probe, error.DuplicateField, &apart);
    try expectStrict(Probe, error.DuplicateField, &([_]u8{0xa2} ++ zero ++ [_]u8{0x00} ++ minus ++ [_]u8{0x00}));
    // In a skipped value, in a Raw, and in a pull reader.
    try expectStrict(Probe, error.DuplicateField, &([_]u8{ 0xa1, 0x61, 'z' } ++ apart));
    try std.testing.expectError(error.DuplicateField, strictRaw(&apart));
    // Either alone is a key, with or without the subnormal.
    _ = try strictRaw(&([_]u8{0xa2} ++ zero ++ [_]u8{0x00} ++ small ++ [_]u8{0x00}));
    _ = try strictRaw(&([_]u8{0xa2} ++ small ++ [_]u8{0x00} ++ minus ++ [_]u8{0x00}));
    _ = try strictRaw(&([_]u8{0xa1} ++ minus ++ [_]u8{0x00}));
    // A deterministic write puts out a Raw only if a strict read takes it.
    const bad = RawHolder{ .r = .{ .bytes = &apart } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, bad, .{}, .{ .deterministic = true }));
}

test "a strict read refuses a composite key that holds a float zero, and takes any other composite key" {
    // The one case where equality of keys is not equality of bytes, so the check without records cannot tell.
    const E = error.NonDeterministicEncoding;
    try std.testing.expectError(E, strictRaw(&.{ 0xa1, 0x81, 0xf9, 0x00, 0x00, 0x00 })); // {[0.0]: 0}
    try std.testing.expectError(E, strictRaw(&.{ 0xa1, 0x81, 0xf9, 0x80, 0x00, 0x00 })); // {[-0.0]: 0}
    try std.testing.expectError(E, strictRaw(&.{ 0xa1, 0xa1, 0x01, 0xf9, 0x00, 0x00, 0x00 })); // {{1: 0.0}: 0}
    try std.testing.expectError(E, strictRaw(&.{ 0xa1, 0xa1, 0xf9, 0x00, 0x00, 0x01, 0x00 })); // {{0.0: 1}: 0}
    // A zero before a composite key inside the key is still inside it: {[0.0, {[1]: 2}]: 0}.
    try std.testing.expectError(E, strictRaw(&.{ 0xa1, 0x82, 0xf9, 0x00, 0x00, 0xa1, 0x81, 0x01, 0x02, 0x00 }));
    // The same key twice is a repeat, as its neighbour.
    try std.testing.expectError(error.DuplicateField, strictRaw(&.{ 0xa2, 0x81, 0x01, 0x00, 0x81, 0x01, 0x01 }));
    // Composite keys without a zero, and a zero in a value, are fine: no record is kept for them.
    var none = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'r', 0xa3, 0x81, 0x01, 0x00, 0x81, 0x02, 0x81, 0xf9, 0x00, 0x00, 0xa1, 0x01, 0x02, 0x00 });
    const got = try zerde.cbor.parseSliceAliasedWith(RawHolder, none.allocator(), input.items, .{}, strict);
    try std.testing.expectEqual(@as(usize, 14), got.r.bytes.len);
    // Lenient is not narrower: [0.0] and [-0.0] are the same key there.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x81, 0xf9, 0x00, 0x00, 0x00, 0x81, 0xf9, 0x80, 0x00, 0x00 });
    // The write-side check of a deterministic Raw is the same rule: a composite key with a zero is refused.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const holder = RawHolder{ .r = .{ .bytes = &.{ 0xa1, 0x81, 0xf9, 0x00, 0x00, 0x00 } } };
    try std.testing.expectError(E, zerde.serializeWith(zerde.cbor, &out.writer, holder, .{}, .{ .deterministic = true }));
    // Without the zero it is written.
    const fine = RawHolder{ .r = .{ .bytes = &.{ 0xa1, 0x81, 0x01, 0x00 } } };
    try zerde.serializeWith(zerde.cbor, &out.writer, fine, .{}, .{ .deterministic = true });
}

// ---- fields declared in encoded-key order, and a strict read by merge walk ---------------------------------------

fn FramePair(comptime in_order: bool) type {
    return struct {
        id: u16,
        kind: []const u8,
        flags: u8 = 7,
        note: ?[]const u8 = null,
        tail: u32,
        pub const serde = if (in_order) .{
            .declared_in_order = true,
            .deny_unknown_fields = true,
            .fields = .{ .id = .{ .key = 0 }, .kind = .{ .key = 1 }, .flags = .{ .key = 2 }, .note = .{ .key = 3, .optional = .absent }, .tail = .{ .key = 4 } },
        } else .{
            .deny_unknown_fields = true,
            .fields = .{ .id = .{ .key = 0 }, .kind = .{ .key = 1 }, .flags = .{ .key = 2 }, .note = .{ .key = 3, .optional = .absent }, .tail = .{ .key = 4 } },
        };
    };
}

const Ordered = FramePair(true);

const Unordered = FramePair(false);

test "a type that declares its fields in order reads, strict, as the type that does not does, and writes the same bytes" {
    const frames = [_][]const u8{
        &.{ 0xa5, 0x00, 0x01, 0x01, 0x61, 'k', 0x02, 0x08, 0x03, 0x61, 'n', 0x04, 0x09 }, // every field
        &.{ 0xa3, 0x00, 0x01, 0x01, 0x61, 'k', 0x04, 0x09 }, // the default and the optional are absent
        &.{ 0xa4, 0x00, 0x01, 0x01, 0x61, 'k', 0x03, 0x60, 0x04, 0x09 }, // the optional is empty text
        &.{ 0xa2, 0x01, 0x61, 'k', 0x04, 0x09 }, // the first is missing
        &.{ 0xa2, 0x00, 0x01, 0x01, 0x61, 'k' }, // the last is missing
        &.{ 0xa1, 0x00, 0x01 }, // everything after the first is
        &.{0xa0},
        &.{ 0xa2, 0x01, 0x61, 'k', 0x00, 0x01 }, // out of order
        &.{ 0xa2, 0x00, 0x01, 0x00, 0x02 }, // repeated
        &.{ 0xa4, 0x00, 0x01, 0x01, 0x61, 'k', 0x04, 0x09, 0x05, 0x00 }, // a key the type does not declare
        &.{ 0xa4, 0x00, 0x01, 0x01, 0x61, 'k', 0x03, 0x61, 'n', 0x04, 0x0a },
        &.{ 0xa3, 0x00, 0x01, 0x20, 0x00, 0x04, 0x09 }, // -1 is not a field and sorts after 0
        &.{ 0xa2, 0x00, 0x01, 0x01, 0xf6 }, // a null for the text
    };
    for (frames) |frame| {
        const twin = zerde.cbor.parseSliceWith(Unordered, allocator, frame, .{}, strict);
        const merged = zerde.cbor.parseSliceWith(Ordered, allocator, frame, .{}, strict);
        if (twin) |left| {
            const right = try merged;
            try std.testing.expectEqual(left.id, right.id);
            try std.testing.expectEqualStrings(left.kind, right.kind);
            try std.testing.expectEqual(left.flags, right.flags);
            try std.testing.expectEqualDeep(left.note, right.note);
            try std.testing.expectEqual(left.tail, right.tail);
            zerde.free(allocator, left);
            zerde.free(allocator, right);
        } else |_| {
            // Both refuse it. The error can differ when an input has two faults: the merge walk reports an absent required field
            // when the key after it arrives, the other at the end of the map (the cases below pin each one alone).
            if (merged) |value| {
                zerde.free(allocator, value);
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }
    // The errors, named: a missing field (the unsorted frame lacks `id` when `kind` arrives), an unsorted key, a repeated one, an undeclared one.
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Ordered, allocator, frames[3], .{}, strict));
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Ordered, allocator, frames[4], .{}, strict));
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Ordered, allocator, frames[7], .{}, strict));
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Ordered, allocator, &.{ 0xa4, 0x00, 0x01, 0x01, 0x61, 'k', 0x04, 0x09, 0x03, 0x61, 'n' }, .{}, strict));
    try std.testing.expectError(error.DuplicateField, zerde.cbor.parseSliceWith(Ordered, allocator, frames[8], .{}, strict));
    try std.testing.expectError(error.UnknownField, zerde.cbor.parseSliceWith(Ordered, allocator, frames[9], .{}, strict));
    // A lenient read does not rely on order: the same type takes keys in any order, through the walk it has always had.
    const lenient = try zerde.cbor.parseSlice(Ordered, allocator, &.{ 0xa3, 0x04, 0x09, 0x01, 0x61, 'k', 0x00, 0x01 });
    defer zerde.free(allocator, lenient);
    try std.testing.expectEqual(@as(u32, 9), lenient.tail);
    try std.testing.expectError(error.DuplicateField, zerde.cbor.parseSlice(Ordered, allocator, &.{ 0xa2, 0x00, 0x01, 0x00, 0x02 }));
    // The write is the same bytes: the declaration is the canonical order.
    const value: Unordered = .{ .id = 1, .kind = "k", .flags = 8, .note = "n", .tail = 9 };
    var left: std.Io.Writer.Allocating = .init(allocator);
    defer left.deinit();
    try zerde.serializeWith(zerde.cbor, &left.writer, value, .{}, .{ .deterministic = true });
    var right: std.Io.Writer.Allocating = .init(allocator);
    defer right.deinit();
    try zerde.serializeWith(zerde.cbor, &right.writer, Ordered{ .id = 1, .kind = "k", .flags = 8, .note = "n", .tail = 9 }, .{}, .{ .deterministic = true });
    try std.testing.expectEqualSlices(u8, left.written(), right.written());
    try std.testing.expectEqualSlices(u8, frames[0], right.written());
}

test "a merge walk releases what it read when a later field fails, in a list and in a wire decode" {
    const Many = struct {
        items: []const Ordered,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The second item lacks `tail`; the first was read and the list was allocated.
    const input = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x82, 0xa2, 0x00, 0x01, 0x04, 0x02, 0xa1, 0x00, 0x01 };
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Many, allocator, &input, .{}, strict));
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Many, allocator, &input, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }));
    // Through the wire sink, whose arena is put back.
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    try std.testing.expectError(error.MissingField, support.decodeArena(zerde.cbor, Many, &arena, region.base(), region.bytes[0..input.len], .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64, .max_string_len = 64 } }));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    const ok = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x81, 0xa3, 0x00, 0x01, 0x01, 0x60, 0x04, 0x02 };
    @memcpy(region.bytes[0..ok.len], &ok);
    const decoded = try support.decodeArena(zerde.cbor, Many, &arena, region.base(), region.bytes[0..ok.len], .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64, .max_string_len = 64 } });
    try std.testing.expectEqual(@as(u32, 1), decoded.items.len);
}

test "the declared order is checked against the encoded keys, text and integer, and names the first field out of order" {
    const enc = zerde.cbor.encodeKey;
    const AscendingKeys = struct { a: u8, b: u8, cc: u8, dd: u8 };
    const Bad = struct { b: u8, a: u8 };
    const Long = struct { aa: u8, b: u8 };
    const Same = struct {
        x: u8,
        y: u8,
        pub const serde = .{ .fields = .{ .x = .{ .key = 3 }, .y = .{ .key = 3 } } };
    };
    const Ints = struct {
        zero: u8,
        one: u8,
        minus: u8,
        pub const serde = .{ .fields = .{ .zero = .{ .key = 0 }, .one = .{ .key = 1 }, .minus = .{ .key = -1 } } };
    };
    const TextThenNumber = struct {
        text: u8,
        number: u8,
        pub const serde = .{ .fields = .{ .number = .{ .key = 1 } } };
    };
    try std.testing.expect(comptime zerde.typed.declaredOrderFault(AscendingKeys, .{}, enc) == null);
    try std.testing.expect(comptime zerde.typed.declaredOrderFault(Ints, .{}, enc) == null);
    const bad = comptime zerde.typed.declaredOrderFault(Bad, .{}, enc).?;
    try std.testing.expectEqualStrings("a", bad.field);
    try std.testing.expectEqualStrings("b", bad.previous);
    // Shorter keys sort first, so `b` before `aa`, not after.
    try std.testing.expectEqualStrings("b", (comptime zerde.typed.declaredOrderFault(Long, .{}, enc).?).field);
    // A key twice is not after itself.
    try std.testing.expectEqualStrings("y", (comptime zerde.typed.declaredOrderFault(Same, .{}, enc).?).field);
    // An integer key sorts before a text key: a text key first, then a number, is out of order.
    try std.testing.expectEqualStrings("number", (comptime zerde.typed.declaredOrderFault(TextThenNumber, .{}, enc).?).field);
    // A call site's key override changes the order the check sees.
    const renamed = .{ .fields = .{ .b = .{ .key = 9 } } };
    try std.testing.expectEqualStrings("b", (comptime zerde.typed.declaredOrderFault(AscendingKeys, renamed, enc).?).field);
}
