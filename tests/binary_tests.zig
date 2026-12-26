//! The binary format, MessagePack and BSON with hostile input.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

// The binary format, MessagePack and BSON with hostile input.

test "bin carries the ends of the 64-bit integers" {
    const T = struct { a: i64, b: i64, c: u64, d: u64, e: i64 };
    const value: T = .{ .a = std.math.minInt(i64), .b = std.math.maxInt(i64), .c = 0, .d = std.math.maxInt(u64), .e = -1 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.bin.serialize(&out.writer, value);
    try std.testing.expectEqualDeep(value, try zerde.bin.parseSlice(T, allocator, out.written()));
}

test "bin refuses a varint with a bit above 64" {
    for ([_][]const u8{
        "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x02",
        "\x81\x80\x80\x80\x80\x80\x80\x80\x80\x7e",
        "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x81\x00",
    }) |input| {
        try std.testing.expectError(error.IntegerOverflow, zerde.bin.parseSlice(u64, allocator, input));
    }
    // A longer spelling of a value is read.
    try std.testing.expectEqual(@as(u64, 0), try zerde.bin.parseSlice(u64, allocator, "\x80\x80\x00"));
}

test "bin holds pointers and arrays together to 128 levels" {
    const Node = struct { next: ?*const @This() };
    const hostile = try allocator.alloc(u8, 1 << 20);
    defer allocator.free(hostile);
    @memset(hostile, 1);
    try std.testing.expectError(error.BinaryNestingTooDeep, zerde.bin.parseSlice(Node, allocator, hostile));

    var input: [130]u8 = @splat(1);
    input[128] = 0;
    const list = try zerde.bin.parseSlice(Node, allocator, input[0..129]);
    zerde.free(allocator, list);
    input[128] = 1;
    input[129] = 0;
    try std.testing.expectError(error.BinaryNestingTooDeep, zerde.bin.parseSlice(Node, allocator, &input));

    // A list and a pointer at each level: 63 of them and the empty list at the end are 127 containers.
    const Tree = struct { kids: []const *const @This() };
    var tree: [65]u8 = @splat(1);
    tree[63] = 0;
    const deep = try zerde.bin.parseSlice(Tree, allocator, tree[0..64]);
    zerde.free(allocator, deep);
    tree[63] = 1;
    tree[64] = 0;
    try std.testing.expectError(error.BinaryNestingTooDeep, zerde.bin.parseSlice(Tree, allocator, &tree));

    // Pointers beside each other do not add up.
    const Pair = struct { first: *const u8, second: *const u8 };
    const pairs = try zerde.bin.parseSlice([]const Pair, allocator, "\x82\x01" ++ &@as([260]u8, @splat(7)));
    defer zerde.free(allocator, pairs);
    try std.testing.expectEqual(@as(usize, 130), pairs.len);
}

test "msgpack skips an extension value by its length" {
    const T = struct { a: u8 };
    const extensions = [_][]const u8{
        "\xd4\x01\x00",
        "\xd5\x01\x00\x00",
        "\xd6\xff\x00\x00\x00\x00",
        "\xd7\xff" ++ &@as([8]u8, @splat(0)),
        "\xd8\x01" ++ &@as([16]u8, @splat(0)),
        "\xc7\x02\x05\x00\x00",
        "\xc8\x00\x02\x05\x00\x00",
        "\xc9\x00\x00\x00\x02\x05\x00\x00",
    };
    for (extensions) |extension| {
        const input = try std.mem.concat(allocator, u8, &.{ "\x82\xa1x", extension, "\xa1a\x07" });
        defer allocator.free(input);
        try std.testing.expectEqual(@as(u8, 7), (try zerde.msgpack.parseSlice(T, allocator, input)).a);
        // Cut inside the extension.
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.msgpack.parseSlice(T, allocator, input[0 .. 3 + extension.len - 1]));
        // A dynamic read keeps it: the timestamp one as a time, any other as an item of MessagePack's own.
        var value = try zerde.value.parseSlice(zerde.msgpack, allocator, input);
        defer value.deinit(allocator);
        const kept = value.object[0].value;
        try std.testing.expect(if (extension[1] == 0xff) kept == .timestamp else kept == .native);
    }
    try std.testing.expectError(error.UnexpectedToken, zerde.msgpack.parseSlice(T, allocator, "\x82\xa1x\xc1\xa1a\x07"));
}

test "msgpack compares the keys of a skipped map by value" {
    const T = struct { a: u8 = 0 };
    const one_key = [_][2][]const u8{
        .{ "\x01", "\x01" },
        .{ "\x01", "\xcc\x01" },
        .{ "\x01", "\xd3\x00\x00\x00\x00\x00\x00\x00\x01" },
        .{ "\xff", "\xd0\xff" },
        .{ "\xa1k", "\xd9\x01k" },
        .{ "\xc4\x01k", "\xc5\x00\x01k" },
        .{ "\xca\x3f\x80\x00\x00", "\xcb\x3f\xf0\x00\x00\x00\x00\x00\x00" },
        .{ "\xc0", "\xc0" },
        .{ "\x91\x01", "\x91\x01" },
    };
    const two_keys = [_][2][]const u8{
        .{ "\x01", "\x02" },
        .{ "\x01", "\xca\x3f\x80\x00\x00" },
        .{ "\x01", "\xa1\x01" },
        .{ "\xa1k", "\xc4\x01k" },
        .{ "\xa1k", "\xa1j" },
        .{ "\xc0", "\xc2" },
        // An array is compared by its bytes, so two spellings of one are two keys.
        .{ "\x91\x01", "\x91\xcc\x01" },
    };
    for (one_key) |keys| {
        const input = try std.mem.concat(allocator, u8, &.{ "\x81\xa1x\x82", keys[0], "\x00", keys[1], "\x00" });
        defer allocator.free(input);
        try std.testing.expectError(error.DuplicateField, zerde.msgpack.parseSlice(T, allocator, input));
    }
    for (two_keys) |keys| {
        const input = try std.mem.concat(allocator, u8, &.{ "\x81\xa1x\x82", keys[0], "\x00", keys[1], "\x00" });
        defer allocator.free(input);
        _ = try zerde.msgpack.parseSlice(T, allocator, input);
    }
}

/// A BSON document of the elements `body`.
fn bsonDocument(body: []const u8) ![]u8 {
    const document = try allocator.alloc(u8, body.len + 5);
    std.mem.writeInt(i32, document[0..4], @intCast(document.len), .little);
    @memcpy(document[4..][0..body.len], body);
    document[document.len - 1] = 0;
    return document;
}

test "bson skips an unknown member of any type, and refuses it in a field" {
    const T = struct { a: i32 };
    const members = [_][]const u8{
        "\x07_id\x00" ++ &@as([12]u8, @splat(1)), // ObjectId
        "\x0bre\x00a+\x00i\x00", // regular expression
        "\x13dec\x00" ++ &@as([16]u8, @splat(3)), // decimal128
        "\x06u\x00", // undefined
    };
    for (members) |member| {
        const input = try std.mem.concat(allocator, u8, &.{ member, "\x10a\x00\x07\x00\x00\x00" });
        defer allocator.free(input);
        const document = try bsonDocument(input);
        defer allocator.free(document);
        try std.testing.expectEqual(@as(i32, 7), (try zerde.bson.parseSlice(T, allocator, document)).a);
        // A dynamic read keeps it, as an item of BSON's own.
        var value = try zerde.value.parseSlice(zerde.bson, allocator, document);
        defer value.deinit(allocator);
        try std.testing.expectEqual(member[0], value.object[0].value.native.bson.type);

        // The same element under the name of the field.
        const name_end = std.mem.indexOfScalarPos(u8, member, 1, 0).?;
        const declared = try std.mem.concat(allocator, u8, &.{ member[0..1], "a", member[name_end..] });
        defer allocator.free(declared);
        const refused = try bsonDocument(declared);
        defer allocator.free(refused);
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(T, allocator, refused));
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct { a: ?i32 }, allocator, refused));
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct { a: struct {} }, allocator, refused));
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct { a: []const u8 }, allocator, refused));
        // Fields whose read goes by the kind of the value alone.
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct { a: enum { x } }, allocator, refused));
        try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct { a: [12]u8 }, allocator, refused));
    }
    // A type that the specification does not define.
    const undefined_type = try bsonDocument("\x55x\x00");
    defer allocator.free(undefined_type);
    try std.testing.expectError(error.UnsupportedBsonType, zerde.bson.parseSlice(struct {}, allocator, undefined_type));
}

test "bson reads the data of a binary of subtype 2" {
    const T = struct { a: zerde.ByteString };
    const good = try bsonDocument("\x05a\x00\x06\x00\x00\x00\x02\x02\x00\x00\x00hi");
    defer allocator.free(good);
    const read = try zerde.bson.parseSlice(T, allocator, good);
    defer zerde.free(allocator, read);
    try std.testing.expectEqualStrings("hi", read.a.bytes);

    for ([_][]const u8{
        "\x05a\x00\x06\x00\x00\x00\x02\x03\x00\x00\x00hi",
        "\x05a\x00\x06\x00\x00\x00\x02\x01\x00\x00\x00hi",
        "\x05a\x00\x02\x00\x00\x00\x02hi",
    }) |body| {
        const bad = try bsonDocument(body);
        defer allocator.free(bad);
        try std.testing.expectError(error.InvalidBinaryLength, zerde.bson.parseSlice(T, allocator, bad));
        // Skipped, it is checked all the same.
        try std.testing.expectError(error.InvalidBinaryLength, zerde.bson.parseSlice(struct {}, allocator, bad));
    }
}

test "bson checks a skipped boolean and a length that passes the input" {
    const bad_bool = try bsonDocument("\x08x\x00\x02");
    defer allocator.free(bad_bool);
    try std.testing.expectError(error.InvalidBooleanValue, zerde.bson.parseSlice(struct {}, allocator, bad_bool));
    const good_bool = try bsonDocument("\x08x\x00\x01");
    defer allocator.free(good_bool);
    _ = try zerde.bson.parseSlice(struct {}, allocator, good_bool);
    // A child document that states more than the input holds.
    const long = try bsonDocument("\x03x\x00\xff\xff\xff\x7f\x00");
    defer allocator.free(long);
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.bson.parseSlice(struct {}, allocator, long));
}

test "bson refuses a length that its prefix cannot hold" {
    var prefix: [4]u8 = undefined;
    try std.testing.expectError(error.LengthMismatch, zerde.bson.writeInt32Prefix(&prefix, @as(usize, std.math.maxInt(i32)) + 1));
}

const BinaryFormats = .{ zerde.bin, zerde.msgpack, zerde.bson };

/// `value` as `Format` writes it when told that its text is valid.
fn writeTrusted(comptime Format: type, value: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(Format, &out.writer, value, .{}, Format.WriteConfig{ .trusted_text = true });
    return out;
}

fn expectTextRefused(comptime Format: type, comptime T: type, input: []const u8) !void {
    try std.testing.expectError(error.InvalidUtf8, Format.parseSlice(T, allocator, input));
    inline for (.{ Format.parseSliceWith, Format.parseSliceAliasedWith }) |parse| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        _ = try parse(T, arena.allocator(), input, .{}, Format.ReadConfig{ .trusted_text = true });
    }
}

test "the binary formats refuse text that is not UTF-8" {
    const Field = struct { s: []const u8 };
    const List = struct { l: []const []const u8 };
    const Inline = struct { a: [1][]const u8 };
    inline for (BinaryFormats) |Format| {
        inline for (.{ Field{ .s = "\xff" }, List{ .l = &.{ "a", "\xff" } }, Inline{ .a = .{"\xff"} } }) |value| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, value));
            var written = try writeTrusted(Format, value);
            defer written.deinit();
            try expectTextRefused(Format, @TypeOf(value), written.written());
        }
    }
}

test "msgpack and bson refuse a key and a skipped member that are not UTF-8" {
    const T = struct { a: u8 = 0 };
    const msgpack_inputs = [_][]const u8{
        "\x81\xa1x\xa1\xff", // a skipped string
        "\x81\xa1\xff\x01", // a skipped member's key
        "\x81\xa1x\x91\xa1\xff", // inside a skipped array
        "\x81\xa1x\x81\xa1\xff\x01", // a key of a skipped map
        "\x81\xa1x\x81\x01\xa1\xff", // a value of a skipped map
    };
    for (msgpack_inputs) |input| try expectTextRefused(zerde.msgpack, T, input);

    const bson_bodies = [_][]const u8{
        "\x02x\x00\x02\x00\x00\x00\xff\x00", // a skipped string
        "\x0a\xff\x00", // a skipped member's key
        "\x03x\x00\x08\x00\x00\x00\x0a\xff\x00\x00", // a key of a skipped document
        "\x04x\x00\x0e\x00\x00\x00\x020\x00\x02\x00\x00\x00\xff\x00\x00", // inside a skipped array
        "\x0bx\x00\xff\x00\x00", // a pattern
        "\x0bx\x00a\x00\xff\x00", // its options
        "\x0dx\x00\x02\x00\x00\x00\xff\x00", // code
    };
    for (bson_bodies) |body| {
        const input = try bsonDocument(body);
        defer allocator.free(input);
        try expectTextRefused(zerde.bson, T, input);
    }
    // The keys of an array are not checked.
    const array_key = try bsonDocument("\x04x\x00\x08\x00\x00\x00\x0a\xff\x00\x00");
    defer allocator.free(array_key);
    _ = try zerde.bson.parseSlice(T, allocator, array_key);

    // A key kept as data: of a sorted map and of a `Value`.
    const msgpack_key = "\x81\xa1m\x81\xa1\xff\x01";
    const bson_key = try bsonDocument("\x03m\x00\x0c\x00\x00\x00\x10\xff\x00\x01\x00\x00\x00\x00");
    defer allocator.free(bson_key);
    const Map = struct { m: zerde.SortedMap(u8) };
    try expectTextRefused(zerde.msgpack, Map, msgpack_key);
    try expectTextRefused(zerde.bson, Map, bson_key);
    const msgpack_value = "\x81\xa1s\xa1\xff";
    const bson_value = try bsonDocument("\x02s\x00\x02\x00\x00\x00\xff\x00");
    defer allocator.free(bson_value);
    inline for (.{ zerde.msgpack, zerde.bson }, .{ .{ msgpack_key, msgpack_value }, .{ bson_key, bson_value } }) |Format, inputs| {
        for ([_][]const u8{ inputs[0], inputs[1] }) |input| {
            try std.testing.expectError(error.InvalidUtf8, zerde.value.parseSlice(Format, allocator, input));
            var read = try zerde.value.parseSliceWith(Format, allocator, input, Format.ReadConfig{ .trusted_text = true });
            read.deinit(allocator);
        }
    }
}

test "the binary formats carry any bytes in a byte field" {
    const T = struct { a: [2]u8, b: zerde.ByteString };
    const value: T = .{ .a = .{ 0xff, 0 }, .b = .{ .bytes = "\xff\x00" } };
    inline for (BinaryFormats) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        const read = try Format.parseSlice(T, allocator, out.written());
        defer zerde.free(allocator, read);
        try std.testing.expectEqualDeep(value, read);
    }
}

test "an aliased read of a binary format keeps the caller's config" {
    const T = struct { s: []const u8 };
    inline for (BinaryFormats) |Format| {
        var written = try writeTrusted(Format, T{ .s = "\xff" });
        defer written.deinit();
        const config: Format.ReadConfig = .{ .trusted_text = true };
        const read = try Format.parseSliceAliasedWith(T, allocator, written.written(), .{}, config);
        const start = @intFromPtr(written.written().ptr);
        try std.testing.expect(@intFromPtr(read.s.ptr) >= start and @intFromPtr(read.s.ptr) < start + written.written().len);
    }
}

test "bin holds the lists of items that take no input to a limit" {
    const Empty = struct {};
    const Boxed = struct { p: *const Empty };
    const huge = "\xff\xff\xff\xff\x0f";
    // A small buffer, so that a read without the limit fails instead of taking the host's memory.
    var buffer: [1 << 16]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    inline for (.{ []const *const Empty, []const Boxed, []const *const Boxed }) |T| {
        try std.testing.expectError(error.LengthOutOfBounds, zerde.bin.parseSlice(T, fixed.allocator(), huge));
    }
    // The limit counts the pointer and what it points at, and all the lists of a read together.
    const limit: zerde.bin.ReadConfig = .{ .limits = .{ .max_input_bytes = 200 * @sizeOf(usize) + 10 } };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Lists = []const []const *const Empty;
    _ = try zerde.bin.parseSliceWith(Lists, arena.allocator(), "\x01\x96\x01", .{}, limit);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.bin.parseSliceWith(Lists, arena.allocator(), "\x02\x96\x01\x96\x01", .{}, limit));
    const Twice = []const *const Boxed;
    _ = try zerde.bin.parseSliceWith(Twice, arena.allocator(), "\x64", .{}, limit);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.bin.parseSliceWith(Twice, arena.allocator(), "\x96\x01", .{}, limit));
}

test "bson refuses to write a float wider than 64 bits" {
    inline for (.{ f80, f128 }) |Float| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.testing.expectError(error.UnsupportedType, zerde.bson.serialize(&out.writer, struct { a: Float }{ .a = std.math.floatMax(Float) }));
    }
}

/// Enough long names that walking them at compile time needs more than the default quota.
const ManyLongNames = struct {
    someRatherLongFieldNameForTheQuotaNumber0: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber1: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber2: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber3: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber4: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber5: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber6: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber7: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber8: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber9: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber10: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber11: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber12: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber13: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber14: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber15: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber16: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber17: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber18: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber19: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber20: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber21: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber22: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber23: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber24: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber25: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber26: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber27: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber28: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber29: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber30: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber31: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber32: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber33: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber34: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber35: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber36: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber37: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber38: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber39: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber40: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber41: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber42: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber43: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber44: u8 = 0,
    someRatherLongFieldNameForTheQuotaNumber45: u8 = 0,

    pub const serde = .{ .rename_all = .snake_case };
};

test "msgpack and bson read a struct of many long field names" {
    _ = try zerde.msgpack.parseSlice(ManyLongNames, allocator, "\x80");
    _ = try zerde.bson.parseSlice(ManyLongNames, allocator, "\x05\x00\x00\x00\x00");
}

/// Writes `value` with `bin` under `cfg`, expects exactly `bytes`, and reads it back.
fn expectBin(value: anytype, comptime cfg: anytype, bytes: []const u8) !void {
    const T = @TypeOf(value);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.bin.serializeWith(&out.writer, value, cfg, .{});
    try std.testing.expectEqualSlices(u8, bytes, out.written());
    const back = try zerde.bin.parseSliceWith(T, allocator, out.written(), cfg, .{});
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(value, back);
}

test "bin writes every member, whatever leaves a null out in a format with names" {
    const Omit = struct {
        x: ?u8 = null,
        y: u8 = 7,
        pub const serde = .{ .omit_null_fields = true };
    };
    try expectBin(Omit{}, .{}, "\x00\x07");
    try expectBin(Omit{ .x = 1 }, .{}, "\x01\x01\x07");
    const Plain = struct { x: ?u8, y: u8 };
    try expectBin(Plain{ .x = null, .y = 7 }, .{ .omit_null_fields = true }, "\x00\x07");
    const Absent = struct {
        x: ?u8 = null,
        y: u8,
        pub const serde = .{ .fields = .{ .x = .{ .optional = .absent } } };
    };
    try expectBin(Absent{ .y = 7 }, .{}, "\x00\x07");
}

test "bin tells an absent nested optional from a null one" {
    const T = struct { x: ??[]const u8, y: u8 };
    try expectBin(T{ .x = null, .y = 7 }, .{}, "\x00\x07");
    try expectBin(T{ .x = @as(?[]const u8, null), .y = 7 }, .{}, "\x01\x00\x07");
    try expectBin(T{ .x = "a", .y = 7 }, .{ .omit_null_fields = true }, "\x01\x01\x01a\x07");
    try std.testing.expectError(error.InvalidOptionalTag, zerde.bin.parseSlice(T, allocator, "\x02\x07"));
    // A bad presence byte of either level is named with its field, as is the end of the input.
    for ([_][]const u8{ "\x02\x07", "\x01\x02\x07", "" }) |input| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expect(std.meta.isError(zerde.parseSliceWithDiagnostics(zerde.bin, T, allocator, input, &diagnostic, .{}, .{})));
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try diagnostic.format(&text.writer, error.InvalidOptionalTag);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "root.x") != null);
    }
    // What the read holds is released when a later member fails.
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.bin.parseSlice(T, allocator, "\x01\x01\x01a"));
}

test "bin takes no order and no key from the names" {
    const Ordered = struct {
        bb: u8,
        a: u8,
        pub const serde = .{ .field_order = .bytewise };
    };
    try expectBin(Ordered{ .bb = 1, .a = 2 }, .{}, "\x01\x02");
    const Plain = struct { bb: u8, a: u8 };
    try expectBin(Plain{ .bb = 1, .a = 2 }, .{ .field_order = .length_first }, "\x01\x02");
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, comptime zerde.reflect.writeOrder(Ordered, zerde.bin, .{}, .{}));

    const Keyed = struct {
        x: u8,
        pub const serde = .{ .fields = .{ .x = .{ .key = 9 } } };
    };
    try expectBin(Keyed{ .x = 1 }, .{}, "\x01");
    const Choice = union(enum) {
        get: Keyed,
        put: void,
        pub const serde = .{ .fields = .{ .get = .{ .key = 2 }, .put = .{ .key = 3 } } };
    };
    try expectBin(Choice{ .get = .{ .x = 5 } }, .{}, "\x00\x05");
    try expectBin(@as(Choice, .put), .{}, "\x01");
}
