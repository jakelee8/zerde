//! The items of one format's own: `bson.ObjectId`, `bson.Decimal128`, `bson.Element`, `msgpack.Ext`, and what a dynamic
//! `Value` keeps as `native`. Each fixture of another encoder names it, its version and the call.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;
const Value = zerde.Value;
const bson = zerde.bson;
const msgpack = zerde.msgpack;

/// The bytes of `text`, hex digits.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// pymongo 4.20.3: bson.encode of {"double": 1.5, "string": "s", "document": {"a": 1}, "array": [1], "binary": Binary(b"\x01\x02", 0),
// "old": Binary(b"\x01\x02", 2), "uuid": Binary(bytes(range(16)), 4), "user": Binary(b"x", 128),
// "oid": ObjectId("0102030405060708090a0b0c"), "bool": True, "date": datetime(2026, 12, 24, 19, 26, 20, 500000, tzinfo=utc),
// "null": None, "regex": Regex("a+", "i"), "code": Code("f()"), "scoped": Code("f()", {"x": 1}), "int32": 7,
// "timestamp": Timestamp(5, 1), "int64": Int64(8), "decimal": Decimal128("1.5"), "min": MinKey(), "max": MaxKey()}
const pymongo = hex("4801000001646f75626c6500000000000000f83f02737472696e670002000000730003646f63756d656e74000c0000001061000100000000046172726179000c00000010300001000000000562696e6172790002000000000102056f6c640006000000020200000001020575756964001000000004000102030405060708090a0b0c0d0e0f057573657200010000008078076f6964000102030405060708090a0b0c08626f6f6c000109646174650054c584a9a20100000a6e756c6c000b726567657800612b0069000d636f64650004000000662829000f73636f706564001800000004000000662829000c000000107800010000000010696e74333200070000001174696d657374616d7000010000000500000012696e74363400080000000000000013646563696d616c000f000000000000000000000000003e30ff6d696e007f6d61780000");

// What a write of that document puts out: the old binary subtype 2 as 0, and the 64-bit 8 as a 32-bit integer. pymongo
// 4.20.3 writes these bytes for the same document with Binary(b"\x01\x02", 0) and 8.
const pymongo_kept = hex("4001000001646f75626c6500000000000000f83f02737472696e670002000000730003646f63756d656e74000c0000001061000100000000046172726179000c00000010300001000000000562696e6172790002000000000102056f6c6400020000000001020575756964001000000004000102030405060708090a0b0c0d0e0f057573657200010000008078076f6964000102030405060708090a0b0c08626f6f6c000109646174650054c584a9a20100000a6e756c6c000b726567657800612b0069000d636f64650004000000662829000f73636f706564001800000004000000662829000c000000107800010000000010696e74333200070000001174696d657374616d7000010000000500000010696e743634000800000013646563696d616c000f000000000000000000000000003e30ff6d696e007f6d61780000");

// bson 8.0.0 (npm, Node 26.15.1): BSON.serialize of {double: new Double(1.5), string: "s", document: {a: 1}, array: [1],
// binary: new Binary(Buffer.from([1, 2]), 0), old: new Binary(Buffer.from([1, 2]), 2), uuid: new Binary(<bytes 0 to 15>, 4),
// user: new Binary(Buffer.from("x"), 128), oid: new ObjectId("0102030405060708090a0b0c"), bool: true,
// date: new Date("2026-12-24T19:26:20.5Z"), null: null, regex: new BSONRegExp("a+", "i"), symbol: new BSONSymbol("sym"),
// code: new Code("f()"), scoped: new Code("f()", {x: 1}), int32: 7, timestamp: new Timestamp({t: 5, i: 1}),
// int64: Long.fromNumber(8), decimal: Decimal128.fromString("1.5"), min: new MinKey(), max: new MaxKey(),
// ref: new DBRef("c", new ObjectId("0102030405060708090a0b0c"))}
const js = hex("7f01000001646f75626c6500000000000000f83f02737472696e670002000000730003646f63756d656e74000c0000001061000100000000046172726179000c00000010300001000000000562696e6172790002000000000102056f6c640006000000020200000001020575756964001000000004000102030405060708090a0b0c0d0e0f057573657200010000008078076f6964000102030405060708090a0b0c08626f6f6c000109646174650054c584a9a20100000a6e756c6c000b726567657800612b0069000e73796d626f6c000400000073796d000d636f64650004000000662829000f73636f706564001800000004000000662829000c000000107800010000000010696e74333200070000001174696d657374616d7000010000000500000012696e74363400080000000000000013646563696d616c000f000000000000000000000000003e30ff6d696e007f6d61780003726566002200000002247265660002000000630007246964000102030405060708090a0b0c0000");

/// What `js` is written back as, as `pymongo_kept`.
const js_kept = hex("7701000001646f75626c6500000000000000f83f02737472696e670002000000730003646f63756d656e74000c0000001061000100000000046172726179000c00000010300001000000000562696e6172790002000000000102056f6c6400020000000001020575756964001000000004000102030405060708090a0b0c0d0e0f057573657200010000008078076f6964000102030405060708090a0b0c08626f6f6c000109646174650054c584a9a20100000a6e756c6c000b726567657800612b0069000e73796d626f6c000400000073796d000d636f64650004000000662829000f73636f706564001800000004000000662829000c000000107800010000000010696e74333200070000001174696d657374616d7000010000000500000010696e743634000800000013646563696d616c000f000000000000000000000000003e30ff6d696e007f6d61780003726566002200000002247265660002000000630007246964000102030405060708090a0b0c0000");

fn member(value: Value, name: []const u8) Value {
    for (value.object) |entry| if (std.mem.eql(u8, entry.key.bytes, name)) return entry.value;
    unreachable;
}

fn expectWrite(comptime Format: type, expected: []const u8, value: Value) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serialize(Format, &out.writer, value);
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

fn expectUnwritable(comptime Format: type, expected: anyerror, value: Value) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(expected, zerde.value.serialize(Format, &out.writer, value));
}

test "a document with every BSON element type comes back with the same types and values" {
    for ([_][2][]const u8{ .{ &pymongo, &pymongo_kept }, .{ &js, &js_kept } }) |case| {
        var value = try zerde.value.parseSlice(bson, allocator, case[0]);
        defer value.deinit(allocator);
        try expectWrite(bson, case[1], value);
        var again = try zerde.value.parseSlice(bson, allocator, case[1]);
        defer again.deinit(allocator);
        try std.testing.expect(value.eql(again));

        try std.testing.expect(member(value, "date") == .timestamp);
        try std.testing.expectEqual(@as(i96, 1_798_140_380_500) * std.time.ns_per_ms, member(value, "date").timestamp.nanoseconds);
        try std.testing.expectEqualStrings("\x01\x02", member(value, "old").bytes.bytes);
        try std.testing.expectEqualSlices(u8, &hex("000102030405060708090a0b0c0d0e0f"), &member(value, "uuid").uuid.bytes);
        inline for (.{
            .{ "user", 0x05 },   .{ "oid", 0x07 },       .{ "regex", 0x0b },   .{ "code", 0x0d },
            .{ "scoped", 0x0f }, .{ "timestamp", 0x11 }, .{ "decimal", 0x13 }, .{ "min", 0xff },
            .{ "max", 0x7f },
        }) |expected| try std.testing.expectEqual(@as(u8, expected[1]), member(value, expected[0]).native.kind.bson);
    }
}

test "the other BSON element types, undefined, the pointer and the symbol, are native too" {
    // bson 8.0.0 (npm): BSON.serialize({u: undefined}, {ignoreUndefined: false}) writes a null; the undefined, DBPointer and
    // symbol elements below are written by hand after the BSON specification 1.1, which deprecates them.
    const document = hex("26000000067500" ++ "0c70000200000063000102030405060708090a0b0c" ++ "0e7300020000007300" ++ "00");
    var value = try zerde.value.parseSlice(bson, allocator, &document);
    defer value.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0x06), member(value, "u").native.kind.bson);
    try std.testing.expectEqual(@as(u8, 0x0c), member(value, "p").native.kind.bson);
    try std.testing.expectEqual(@as(u8, 0x0e), member(value, "s").native.kind.bson);
    try expectWrite(bson, &document, value);
}

const Mongo = struct {
    oid: bson.ObjectId,
    decimal: bson.Decimal128,
    regex: bson.Element,
    uuid: bson.Element,
    string: bson.Element,
    date: ?bson.Element,
    null: ?bson.Element,
    min: ?bson.Element,
    maybe: ?bson.ObjectId = null,
};

test "a typed read and write of BSON's own items" {
    const decoded = try zerde.parseSlice(bson, Mongo, allocator, &pymongo);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &hex("0102030405060708090a0b0c"), &decoded.oid.bytes);
    try std.testing.expectEqualSlices(u8, &hex("0f000000000000000000000000003e30"), &decoded.decimal.bytes);
    try std.testing.expectEqual(@as(u8, 0x0b), decoded.regex.type);
    try std.testing.expectEqualStrings("a+\x00i\x00", decoded.regex.data);
    try std.testing.expectEqualSlices(u8, &(hex("1000000004") ++ hex("000102030405060708090a0b0c0d0e0f")), decoded.uuid.data);
    try std.testing.expectEqualStrings("\x02\x00\x00\x00s\x00", decoded.string.data);
    try std.testing.expectEqual(@as(u8, 0x09), decoded.date.?.type);
    try std.testing.expect(decoded.null == null);
    try std.testing.expectEqual(@as(u8, 0xff), decoded.min.?.type);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(bson, &out.writer, decoded);
    const again = try zerde.parseSlice(bson, Mongo, allocator, out.written());
    defer zerde.free(allocator, again);
    try std.testing.expectEqualDeep(decoded, again);

    // An aliased read hands out the input's own bytes.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const aliased = try bson.parseSliceAliased(Mongo, arena.allocator(), &pymongo);
    try std.testing.expect(@intFromPtr(aliased.regex.data.ptr) >= @intFromPtr(&pymongo) and @intFromPtr(aliased.regex.data.ptr) < @intFromPtr(&pymongo) + pymongo.len);

    try std.testing.expectError(error.UnsupportedBsonType, zerde.parseSlice(bson, struct { oid: bson.Decimal128 }, allocator, &pymongo));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(bson, struct { string: bson.ObjectId }, allocator, &pymongo));
    try std.testing.expectError(error.UnsupportedBsonType, zerde.parseSlice(bson, struct { oid: ?u64 }, allocator, &pymongo));
}

test "an element of a type is written when its data is one payload of it" {
    const Doc = struct { e: bson.Element };
    for ([_]bson.Element{
        .{ .type = 0x10, .data = "\x01\x00\x00\x00" },
        .{ .type = 0x0a, .data = "" },
        .{ .type = 0x03, .data = "\x05\x00\x00\x00\x00" },
    }) |element| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(bson, &out.writer, Doc{ .e = element });
        const back = try zerde.parseSlice(bson, Doc, allocator, out.written());
        defer zerde.free(allocator, back);
        try std.testing.expectEqualDeep(element, back.e);
    }
    for ([_]bson.Element{
        .{ .type = 0x10, .data = "\x01\x00\x00" },
        .{ .type = 0x10, .data = "\x01\x00\x00\x00\x00" },
        .{ .type = 0x02, .data = "\x02\x00\x00\x00\xff\x00" },
        .{ .type = 0x55, .data = "" },
    }) |element| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.testing.expectError(error.InvalidNative, zerde.serialize(bson, &out.writer, Doc{ .e = element }));
    }
}

fn nativeOf(kind: u8, data: []const u8) Value {
    return .{ .native = .{ .bytes = data, .allocated = false, .kind = .{ .bson = kind } } };
}

fn inDocument(value: *const Value, entries: *[1]zerde.value.Entry) Value {
    entries[0] = .{ .key = .{ .bytes = "e", .allocated = false }, .value = value.* };
    return .{ .object = entries };
}

test "a native BSON element of a type that a Value has a variant for is refused" {
    var entries: [1]zerde.value.Entry = undefined;
    for ([_]struct { u8, []const u8 }{
        .{ 0x01, "\x00\x00\x00\x00\x00\x00\x00\x00" },
        .{ 0x02, "\x01\x00\x00\x00\x00" },
        .{ 0x03, "\x05\x00\x00\x00\x00" },
        .{ 0x04, "\x05\x00\x00\x00\x00" },
        .{ 0x08, "\x01" },
        .{ 0x09, "\x00\x00\x00\x00\x00\x00\x00\x00" },
        .{ 0x0a, "" },
        .{ 0x10, "\x00\x00\x00\x00" },
        .{ 0x12, "\x00\x00\x00\x00\x00\x00\x00\x00" },
        .{ 0x05, "\x00\x00\x00\x00\x00" },
        .{ 0x05, "\x04\x00\x00\x00\x02\x00\x00\x00\x00" },
        // Not one payload of its type.
        .{ 0x05, "" },
        .{ 0x07, "short" },
    }) |case| {
        const value = nativeOf(case[0], case[1]);
        try expectUnwritable(bson, error.InvalidNative, inDocument(&value, &entries));
    }
}

test "the containers of a native item count for the nesting limit" {
    // A document in a document, 128 deep with the two around it.
    var document: std.ArrayList(u8) = .empty;
    defer document.deinit(allocator);
    try document.appendSlice(allocator, "\x05\x00\x00\x00\x00");
    for (0..127) |_| {
        const inner = document.items.len;
        try document.insertSlice(allocator, 0, "\x00\x00\x00\x00\x03a\x00");
        std.mem.writeInt(u32, document.items[0..4], @intCast(inner + 8), .little);
        try document.append(allocator, 0);
    }
    var entries: [1]zerde.value.Entry = undefined;
    const deep = nativeOf(0x03, document.items);
    try expectUnwritable(bson, error.InvalidNative, inDocument(&deep, &entries));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.BsonNestingTooDeep, zerde.serialize(bson, &out.writer, struct { e: bson.Element }{ .e = .{ .type = 0x03, .data = document.items } }));

    // A CBOR tag around 128 arrays, inside one more.
    var item: [130]u8 = @splat(0x81);
    item[0] = 0xc2;
    item[129] = 0x00;
    var arrays = [_]Value{.{ .native = .{ .bytes = &item, .allocated = false, .kind = .cbor } }};
    try expectUnwritable(zerde.cbor, error.CborNestingTooDeep, .{ .array = &arrays });
}

// msgpack-python 1.2.4: msgpack.packb({"e": msgpack.ExtType(5, b"abc"), "f": msgpack.ExtType(0, b""), "t": msgpack.Timestamp(1, 0)})
const python_ext = hex("83a165c70305616263a166c70000a174d6ff00000001");

test "the extensions that msgpack-python writes" {
    var value = try zerde.value.parseSlice(msgpack, allocator, &python_ext);
    defer value.deinit(allocator);
    try std.testing.expectEqual(@as(i8, 5), member(value, "e").native.kind.msgpack);
    try std.testing.expectEqualStrings("abc", member(value, "e").native.bytes);
    try std.testing.expectEqual(@as(i96, std.time.ns_per_s), member(value, "t").timestamp.nanoseconds);
    try expectWrite(msgpack, &python_ext, value);

    const T = struct { e: msgpack.Ext, f: ?msgpack.Ext, t: msgpack.Ext };
    const decoded = try zerde.parseSlice(msgpack, T, allocator, &python_ext);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualDeep(T{ .e = .{ .type = 5, .data = "abc" }, .f = .{ .type = 0, .data = "" }, .t = .{ .type = -1, .data = "\x00\x00\x00\x01" } }, decoded);
    try expectUnwritable(msgpack, error.InvalidNative, .{ .native = .{ .bytes = "\x00\x00\x00\x01", .allocated = false, .kind = .{ .msgpack = -1 } } });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(msgpack, &out.writer, decoded);
    try std.testing.expectEqualSlices(u8, &python_ext, out.written());

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const aliased = try msgpack.parseSliceAliased(T, arena.allocator(), &python_ext);
    try std.testing.expectEqual(@intFromPtr(&python_ext) + 6, @intFromPtr(aliased.e.data.ptr));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(msgpack, msgpack.Ext, allocator, "\x01"));
    try std.testing.expectError(error.UnexpectedToken, zerde.parseSlice(msgpack, msgpack.Ext, allocator, "\xc1"));
}

test "an extension is written with the shortest head of its length" {
    const lengths = [_]struct { usize, []const u8 }{
        .{ 1, "\xd4" },                     .{ 2, "\xd5" },      .{ 3, "\xc7\x03" },   .{ 4, "\xd6" },           .{ 8, "\xd7" },
        .{ 16, "\xd8" },                    .{ 17, "\xc7\x11" }, .{ 255, "\xc7\xff" }, .{ 256, "\xc8\x01\x00" }, .{ 65535, "\xc8\xff\xff" },
        .{ 65536, "\xc9\x00\x01\x00\x00" },
    };
    for (lengths) |case| {
        const data = try allocator.alloc(u8, case[0]);
        defer allocator.free(data);
        @memset(data, 'x');
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(msgpack, &out.writer, msgpack.Ext{ .type = 7, .data = data });
        try std.testing.expectEqualSlices(u8, case[1], out.written()[0..case[1].len]);
        try std.testing.expectEqual(case[1].len + 1 + case[0], out.written().len);
        const back = try zerde.parseSlice(msgpack, msgpack.Ext, allocator, out.written());
        defer zerde.free(allocator, back);
        try std.testing.expectEqualSlices(u8, data, back.data);
    }
}

// cbor2 6.3.0: cbor2.dumps({"big": 2**64, "neg": -(2**64) - 1, "u": uuid.UUID(int=1), "set": {1},
// "when": datetime(2026, 12, 24, 19, 26, 20, tzinfo=utc)})
const cbor2 = hex("a563626967c249010000000000000000636e6567c3490100000000000000006175d825500000000000000000000000000000000163736574d901028101647768656ec074323032362d31322d32345431393a32363a32305a");

test "the tagged items that cbor2 writes" {
    var value = try zerde.value.parseSlice(zerde.cbor, allocator, &cbor2);
    defer value.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &hex("c249010000000000000000"), member(value, "big").native.bytes);
    try std.testing.expect(member(value, "set") == .native and member(value, "neg") == .native);
    try std.testing.expectEqualSlices(u8, &hex("00000000000000000000000000000001"), &member(value, "u").uuid.bytes);
    try std.testing.expectEqual(@as(i96, 1_798_140_380) * std.time.ns_per_s, member(value, "when").timestamp.nanoseconds);
    try expectWrite(zerde.cbor, &cbor2, value);

    // Behind tag 55799 the item is the same one, and tag 64 around bytes is kept.
    var behind = try zerde.value.parseSlice(zerde.cbor, allocator, &hex("d9d9f7d840426869"));
    defer behind.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &hex("d840426869"), behind.native.bytes);
    var time = try zerde.value.parseSlice(zerde.cbor, allocator, &hex("d9d9f7c100"));
    defer time.deinit(allocator);
    try std.testing.expectEqual(@as(i96, 0), time.timestamp.nanoseconds);

    // A malformed time is an error, as is a tag that the config does not allow, and every tag in a strict read.
    try std.testing.expectError(error.UnexpectedType, zerde.value.parseSlice(zerde.cbor, allocator, &hex("c0f6")));
    try std.testing.expectError(error.InvalidTimestamp, zerde.value.parseSlice(zerde.cbor, allocator, &hex("c06161")));
    try std.testing.expectError(error.UnexpectedTag, zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("c100"), zerde.cbor.ReadConfig{ .mode = .strict }));
    try std.testing.expectError(error.UnexpectedTag, zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("c200"), zerde.cbor.ReadConfig{ .mode = .strict }));
    try std.testing.expectError(error.DuplicateField, zerde.value.parseSlice(zerde.cbor, allocator, &hex("d9012ca2616101616102")));

    // The input can end where an item was due, or the item behind tag 55799.
    for ([_][]const u8{ "", "\x9f", "\xd9\xd9\xf7" }) |bytes| {
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.value.parseSlice(zerde.cbor, allocator, bytes));
    }
}

fn cborOf(bytes: []const u8) Value {
    return .{ .native = .{ .bytes = bytes, .allocated = false, .kind = .cbor } };
}

test "a native CBOR item is one tagged item that a Value has no variant for" {
    for ([_][]const u8{
        "",
        "\x01",
        "\x05",
        "\x62ab",
        "\xc0\x61a",
        "\xc1\x00",
        "\xd8\x25\x50" ++ "0123456789abcdef",
        "\xd9\xd9\xf7\xc2\x40",
        "\xc2",
        "\xc2\x40\x00",
        "\xc2\x62\xff\xfe",
    }) |bytes| try expectUnwritable(zerde.cbor, error.InvalidNative, cborOf(bytes));
}

test "a native item is written in its own format alone" {
    const items = [_]Value{
        cborOf("\xc2\x40"),
        .{ .native = .{ .bytes = "x", .allocated = false, .kind = .{ .msgpack = 1 } } },
        nativeOf(0x06, ""),
    };
    var entries: [1]zerde.value.Entry = undefined;
    for (items) |item| {
        const document = inDocument(&item, &entries);
        if (item.native.kind != .cbor) try expectUnwritable(zerde.cbor, error.NativeValue, document);
        if (item.native.kind != .msgpack) try expectUnwritable(msgpack, error.NativeValue, document);
        if (item.native.kind != .bson) try expectUnwritable(bson, error.NativeValue, document);
        try expectUnwritable(zerde.toml, error.NativeValue, document);
        try expectUnwritable(zerde.yaml, error.NativeValue, document);
        try expectUnwritable(zerde.zon, error.NativeValue, document);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        inline for (.{ false, true }) |canonical| {
            try std.testing.expectError(error.NativeValue, zerde.value.serializeWith(allocator, zerde.json, &out.writer, document, .{ .bytes = .list, .canonical = canonical }));
        }
    }
}

test "a time of a Value is written as each format writes a time" {
    const value: Value = .{ .object = @constCast(&[_]zerde.value.Entry{
        .{ .key = .{ .bytes = "at", .allocated = false }, .value = .{ .timestamp = .{ .nanoseconds = 1_500_000_000 } } },
    }) };
    const stamp = "1970-01-01T00:00:01.5Z";
    try expectWrite(zerde.toml, "at = " ++ stamp ++ "\n", value);
    try expectWrite(zerde.yaml, "\"at\": \"" ++ stamp ++ "\"", value);
    try expectWrite(zerde.zon, ".{.at=\"" ++ stamp ++ "\"}", value);
    try expectWrite(zerde.cbor, "\xa1\x62at\xc0\x76" ++ stamp, value);
    try expectWrite(msgpack, &hex("81a26174d7ff7735940000000001"), value);
    try expectWrite(bson, &hex("11000000096174" ++ "00dc05000000000000" ++ "00"), value);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ false, true }) |canonical| {
        out.clearRetainingCapacity();
        try zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .bytes = .list, .canonical = canonical });
        try std.testing.expectEqualStrings("{\"at\":\"" ++ stamp ++ "\"}", out.written());
    }
    try std.testing.expect(value.eql(value));
    try std.testing.expect(!value.object[0].value.eql(.{ .timestamp = .{ .nanoseconds = 0 } }));
}

test "native items compare by their format, their type and their bytes" {
    const base = nativeOf(0x0b, "a\x00\x00");
    try std.testing.expect(base.eql(nativeOf(0x0b, "a\x00\x00")));
    try std.testing.expect(!base.eql(nativeOf(0x0d, "a\x00\x00")));
    try std.testing.expect(!base.eql(nativeOf(0x0b, "b\x00\x00")));
    try std.testing.expect(!base.eql(cborOf("a\x00\x00")));
    try std.testing.expect(!cborOf("x").eql(base));
    const ext: Value = .{ .native = .{ .bytes = "x", .allocated = false, .kind = .{ .msgpack = 1 } } };
    try std.testing.expect(ext.eql(ext));
    try std.testing.expect(!ext.eql(.{ .native = .{ .bytes = "x", .allocated = false, .kind = .{ .msgpack = 2 } } }));
    try std.testing.expect(!ext.eql(base));
    try std.testing.expect(!ext.eql(.{ .native = .{ .bytes = "y", .allocated = false, .kind = .{ .msgpack = 1 } } }));
    try std.testing.expect(cborOf("x").eql(cborOf("x")) and !cborOf("x").eql(cborOf("y")));
}

test "reflect names a format's own item" {
    try std.testing.expectEqual(zerde.reflect.Kind.native, zerde.reflect.kindOf(bson.ObjectId));
    try std.testing.expectEqual(zerde.reflect.Kind.native, zerde.reflect.kindOf(msgpack.Ext));
}

test "a tag 55799 of a dynamic read meets the checks of every head" {
    try std.testing.expectError(error.UnexpectedTag, zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("d9d9f7c240"), .{ .allowed_tags = &.{2} }));
    try std.testing.expectError(error.UnexpectedTag, zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("d9d9f7c100"), .{ .allowed_tags = &.{1} }));
    try std.testing.expectError(error.TooManyItems, zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("d9d9f7c100"), .{ .limits = .{ .max_items = 2 } }));
    var value = try zerde.value.parseSliceWith(zerde.cbor, allocator, &hex("d9d9f7c100"), .{ .limits = .{ .max_items = 3 } });
    defer value.deinit(allocator);
    try std.testing.expect(value == .timestamp);
}
