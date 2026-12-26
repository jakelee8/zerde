//! `zerde.Timestamp` in each format: what other encoders write for a time, the forms zerde writes, and what a read refuses.
//! Each fixture of another encoder names it, its version and the call.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const Timestamp = zerde.Timestamp;
const strict = support.strict;

const At = struct {
    at: Timestamp,

    pub const serde = .{ .deny_unknown_fields = true };
};
const Both = struct { at: Timestamp, old: Timestamp };
const Maybe = struct {
    at: ?Timestamp,

    pub const serde = .{ .deny_unknown_fields = true };
};

/// 2026-12-24T19:26:20Z and half a second after it.
const whole: Timestamp = .{ .nanoseconds = 1_798_140_380 * std.time.ns_per_s };
const half: Timestamp = .{ .nanoseconds = whole.nanoseconds + 500 * std.time.ns_per_ms };

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSlice(Format, T, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    if (zerde.parseSlice(Format, T, allocator, input)) |value| {
        zerde.free(allocator, value);
        return error.TestUnexpectedSuccess;
    } else |err| try std.testing.expectEqual(expected, err);
}

fn expectWritten(comptime Format: type, expected: []const u8, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(Format, &out.writer, value);
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

fn expectUnwritable(comptime Format: type, expected: anyerror, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(expected, zerde.serialize(Format, &out.writer, value));
}

fn stampOf(comptime stamp: []const u8) !Timestamp {
    const got = try zerde.parseSlice(zerde.json, Timestamp, allocator, "\"" ++ stamp ++ "\"");
    return got;
}

// ---- what other encoders write --------------------------------------------------------------------------------------

test "the times that pymongo and the JavaScript bson package write" {
    // pymongo 4.20.3 (CPython 3.14.10): bson.encode({"at": datetime(2026, 12, 24, 19, 26, 20, 500000, tzinfo=utc),
    // "old": datetime(1969, 12, 31, 23, 59, 59, 999000, tzinfo=utc)}); bson 8.0.0 (npm, Node 26.15.1):
    // BSON.serialize({at: new Date("2026-12-24T19:26:20.5Z"), old: new Date(-1)}) writes the same bytes.
    const input = hex("1e0000000961740054c584a9a2010000096f6c6400ffffffffffffffff00");
    const value: Both = .{ .at = half, .old = .{ .nanoseconds = -std.time.ns_per_ms } };
    try expectRead(zerde.bson, Both, value, &input);
    try expectWritten(zerde.bson, &input, value);
}

test "the times that msgpack-python writes" {
    // msgpack-python 1.2.4: msgpack.packb(value, datetime=True) of datetime(2026, 12, 24, 19, 26, 20, tzinfo=utc), of the
    // same with microsecond=500000, and of datetime(1969, 12, 31, 23, 59, 59, 999000, tzinfo=utc).
    const before: Timestamp = .{ .nanoseconds = -std.time.ns_per_ms };
    inline for (.{
        .{ whole, hex("d6ff6b2d71dc") },
        .{ half, hex("d7ff773594006b2d71dc") },
        .{ before, hex("c70cff3b8b87c0ffffffffffffffff") },
    }) |case| {
        try expectRead(zerde.msgpack, Timestamp, case[0], &case[1]);
        try expectWritten(zerde.msgpack, &case[1], case[0]);
    }
    // msgpack-python 1.2.4: msgpack.packb(msgpack.Timestamp(1798140380, 1)) and packb(msgpack.Timestamp(-1, 999999999))
    try expectRead(zerde.msgpack, Timestamp, .{ .nanoseconds = whole.nanoseconds + 1 }, &hex("d7ff000000046b2d71dc"));
    try expectRead(zerde.msgpack, Timestamp, .{ .nanoseconds = -1 }, &hex("c70cff3b9ac9ffffffffffffffffff"));
}

test "the times that cbor2, cbor-x and Go write" {
    // cbor2 6.3.0: cbor2.dumps(datetime(2026, 12, 24, 19, 26, 20, 500000, tzinfo=utc))
    try expectRead(zerde.cbor, Timestamp, half, &hex("c0781b323032362d31322d32345431393a32363a32302e3530303030305a"));
    // cbor2 6.3.0: cbor2.dumps(..., datetime_as_timestamp=True), with and without the microseconds; cbor-x 1.6.11 (npm):
    // encode(new Date("2026-12-24T19:26:20.5Z")) and encode(new Date("2026-12-24T19:26:20Z")) write the same bytes.
    try expectRead(zerde.cbor, Timestamp, half, &hex("c1fb41dacb5c77200000"));
    try expectRead(zerde.cbor, Timestamp, whole, &hex("c11a6b2d71dc"));
    // cbor2 6.3.0: cbor2.dumps(datetime(2026, 12, 24, 20, 26, 20, tzinfo=timezone(timedelta(hours=1))))
    try expectRead(zerde.cbor, Timestamp, whole, &hex("c07819323032362d31322d32345432303a32363a32302b30313a3030"));
    // Go 1.26.8, github.com/fxamacker/cbor/v2 v2.5.0: EncOptions{Time: TimeRFC3339Nano, TimeTag: EncTagRequired} of
    // time.Date(2026, 12, 24, 20, 26, 20, 1, time.FixedZone("", 3600))
    try expectRead(zerde.cbor, Timestamp, .{ .nanoseconds = whole.nanoseconds + 1 }, &hex("c07823323032362d31322d32345432303a32363a32302e3030303030303030312b30313a3030"));
    // The same library by default: cbor.Marshal of that time writes the seconds with no tag, which could be anything.
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedType, &hex("1a6b2d71dc"));
}

test "the texts of times that Go, JavaScript and PyYAML write" {
    // Go 1.26.8: json.Marshal(map[string]time.Time{"at": time.Date(2026, 12, 24, 20, 26, 20, 1, time.FixedZone("", 3600))})
    try expectRead(zerde.json, At, .{ .at = .{ .nanoseconds = whole.nanoseconds + 1 } }, "{\"at\":\"2026-12-24T20:26:20.000000001+01:00\"}");
    // Node 26.15.1: JSON.stringify({at: new Date("2026-12-24T19:26:20.5Z")})
    try expectRead(zerde.json, At, .{ .at = half }, "{\"at\":\"2026-12-24T19:26:20.500Z\"}");
    // PyYAML 6.0.5: yaml.safe_dump({"at": datetime(2026, 12, 24, 19, 26, 20, 500000, tzinfo=utc)})
    try expectRead(zerde.yaml, At, .{ .at = half }, "at: 2026-12-24 19:26:20.500000+00:00\n");
    // std.zon of Zig 0.17.1, which has no time: std.zon.stringify.serialize(.{ .at = @as([]const u8, "2026-12-24T19:26:20.5Z") }, .{}, writer)
    try expectRead(zerde.zon, At, .{ .at = half }, ".{ .at = \"2026-12-24T19:26:20.5Z\" }");
}

// ---- what zerde writes ----------------------------------------------------------------------------------------------

test "one instant has one form in each format" {
    const value: At = .{ .at = half };
    const stamp = "2026-12-24T19:26:20.5Z";
    try expectWritten(zerde.json, "{\"at\":\"" ++ stamp ++ "\"}", value);
    try expectWritten(zerde.zon, ".{.at=\"" ++ stamp ++ "\"}", value);
    try expectWritten(zerde.cbor, "\xbf\x62at\xc0\x76" ++ stamp ++ "\xff", value);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    try std.testing.expectEqualStrings("\xa1\x62at\x76" ++ stamp, out.written());
    inline for (.{ zerde.json, zerde.yaml, zerde.toml, zerde.zon, zerde.cbor, zerde.msgpack, zerde.bson, zerde.bin }) |Format| {
        try support.expectWritesBack(Format, At, value, .{});
        try support.expectWritesBack(Format, Maybe, .{ .at = half }, .{});
        if (Format != zerde.toml) try support.expectWritesBack(Format, Maybe, .{ .at = null }, .{});
        var list: std.Io.Writer.Allocating = .init(allocator);
        defer list.deinit();
        const Lists = struct { many: []const Timestamp, pair: [2]?Timestamp };
        const many: Lists = .{ .many = &.{ half, whole }, .pair = .{ half, whole } };
        try zerde.serialize(Format, &list.writer, many);
        const got = try zerde.parseSlice(Format, Lists, allocator, list.written());
        defer zerde.free(allocator, got);
        try std.testing.expectEqualDeep(many, got);
    }
}

test "the edges of the years, of a nanosecond and of the MessagePack forms" {
    const first = try stampOf("0000-01-01T00:00:00Z");
    const last = try stampOf("9999-12-31T23:59:59.999999999Z");
    for ([_]Timestamp{ first, last, .{ .nanoseconds = 1 }, .{ .nanoseconds = -1 }, .{ .nanoseconds = 0 } }) |value| {
        inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bin }) |Format| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.serialize(Format, &out.writer, value);
            try expectRead(Format, Timestamp, value, out.written());
        }
    }
    try expectWritten(zerde.json, "\"0000-01-01T00:00:00Z\"", first);
    try expectWritten(zerde.json, "\"9999-12-31T23:59:59.999999999Z\"", last);
    try expectWritten(zerde.json, "\"1969-12-31T23:59:59.999999999Z\"", Timestamp{ .nanoseconds = -1 });
    // An offset may name an instant before the first year, which no text is written for.
    try expectUnwritable(zerde.json, error.TimestampOutOfRange, try stampOf("0000-01-01T00:00:00+00:01"));
    try expectUnwritable(zerde.cbor, error.TimestampOutOfRange, Timestamp{ .nanoseconds = last.nanoseconds + 1 });
    // Every year has its days, leap years included.
    try expectWritten(zerde.json, "\"2000-02-29T12:34:56Z\"", try stampOf("2000-02-29T12:34:56Z"));
    try std.testing.expectEqual(@as(i96, 951_827_696) * std.time.ns_per_s, (try stampOf("2000-02-29T12:34:56Z")).nanoseconds);

    // 2^32 and 2^34 seconds: where the shortest MessagePack form changes.
    const second = std.time.ns_per_s;
    try expectWritten(zerde.msgpack, &hex("d6ffffffffff"), Timestamp{ .nanoseconds = ((1 << 32) - 1) * second });
    try expectWritten(zerde.msgpack, &hex("d7ff0000000100000000"), Timestamp{ .nanoseconds = (1 << 32) * second });
    try expectWritten(zerde.msgpack, &hex("d7ff00000003ffffffff"), Timestamp{ .nanoseconds = ((1 << 34) - 1) * second });
    try expectWritten(zerde.msgpack, &hex("c70cff000000000000000400000000"), Timestamp{ .nanoseconds = (1 << 34) * second });
    for ([_]i96{ std.math.minInt(i64), std.math.maxInt(i64) }) |seconds| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const value: Timestamp = .{ .nanoseconds = seconds * second };
        try zerde.serialize(zerde.msgpack, &out.writer, value);
        try expectRead(zerde.msgpack, Timestamp, value, out.written());
    }
    try expectUnwritable(zerde.msgpack, error.TimestampOutOfRange, Timestamp{ .nanoseconds = std.math.maxInt(i96) });
    try expectUnwritable(zerde.bin, error.TimestampOutOfRange, Timestamp{ .nanoseconds = std.math.minInt(i96) });

    // BSON has milliseconds.
    try expectUnwritable(zerde.bson, error.InexactTimestamp, At{ .at = .{ .nanoseconds = 1 } });
    try expectUnwritable(zerde.bson, error.TimestampOutOfRange, At{ .at = .{ .nanoseconds = (@as(i96, std.math.maxInt(i64)) + 1) * std.time.ns_per_ms } });
    try expectWritten(zerde.bson, &hex("11000000096174000000000000000000" ++ "00"), At{ .at = (Timestamp{ .nanoseconds = 999_999 }).floor(.millisecond) });
    try std.testing.expectEqual(@as(i96, -1000), (Timestamp{ .nanoseconds = -1 }).floor(.microsecond).nanoseconds);
    try std.testing.expectEqual(@as(i96, -std.time.ns_per_s), (Timestamp{ .nanoseconds = -1 }).floor(.second).nanoseconds);
    try std.testing.expectEqual(@as(i96, std.math.minInt(i96)), (Timestamp{ .nanoseconds = std.math.minInt(i96) }).floor(.second).nanoseconds);
}

// ---- what a read takes and refuses ----------------------------------------------------------------------------------

test "a text of a time is RFC 3339 with any offset and case" {
    for ([_][]const u8{
        "\"2026-12-24t19:26:20.5z\"",
        "\"2026-12-24 19:26:20.5Z\"",
        "\"2026-12-24T19:26:20.500000000000Z\"",
        "\"2026-12-24T21:56:20.5+02:30\"",
        "\"2026-12-24T18:26:20.5-01:00\"",
        "\"2026-12-24T19:26:20.5-00:00\"",
    }) |input| try expectRead(zerde.json, Timestamp, half, input);
    for ([_][]const u8{
        "",
        "2026-12-24",
        "2026-12-24T19:26:20",
        "2026-12-24T19:26Z",
        "2026/12-24T19:26:20Z",
        "2026-12/24T19:26:20Z",
        "2026-12-24T19/26:20Z",
        "2026-12-24T19:26/20Z",
        "2026-12-24_19:26:20Z",
        "2026-13-24T19:26:20Z",
        "2026-00-24T19:26:20Z",
        "2026-12-00T19:26:20Z",
        "2026-02-29T19:26:20Z",
        "1900-02-29T19:26:20Z",
        "2026-04-31T19:26:20Z",
        "2026-12-24T24:00:00Z",
        "2026-12-24T19:60:00Z",
        "2016-12-31T23:59:60Z",
        "2026-12-24T19:26:2xZ",
        "2026-12-24T19:26:1:Z",
        "2026-12-24T19:26:20.Z",
        "2026-12-24T19:26:20.5X",
        "2026-12-24T19:26:20.5+01",
        "2026-12-24T19:26:20.5+24:00",
        "2026-12-24T19:26:20.5+01:60",
        "2026-12-24T19:26:20.5+01.00",
        "2026-12-24T19:26:20.5 01:00",
        "2026-12-24T19:26:20Zx",
    }) |stamp| {
        var buffer: [80]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "\"{s}\"", .{stamp});
        try expectRefused(zerde.json, Timestamp, error.InvalidTimestamp, input);
    }
    try expectRefused(zerde.json, Timestamp, error.InexactTimestamp, "\"2026-12-24T19:26:20.0000000001Z\"");
    try expectRefused(zerde.json, Timestamp, error.UnexpectedToken, "1798140380");
}

test "a text of a time is at most 64 bytes, after unescaping, in every format" {
    const zeros: [43]u8 = @splat('0');
    const at_cap = "2026-12-24T19:26:20." ++ zeros ++ "Z";
    const past = "2026-12-24T19:26:20." ++ zeros ++ "0Z";
    comptime std.debug.assert(at_cap.len == 64 and past.len == 65);
    try std.testing.expectEqual(@as(usize, 64), Timestamp.max_read_text);

    try expectRead(zerde.json, Timestamp, whole, "\"" ++ at_cap ++ "\"");
    try expectRefused(zerde.json, Timestamp, error.InvalidTimestamp, "\"" ++ past ++ "\"");
    // The escapes are longer than the cap, the text is not.
    try expectRead(zerde.json, Timestamp, whole, "\"\\u0032" ++ at_cap[1..] ++ "\"");
    try expectRefused(zerde.json, Timestamp, error.InvalidTimestamp, "\"\\u0032" ++ past[1..] ++ "\"");
    try expectRead(zerde.cbor, Timestamp, whole, "\x78\x40" ++ at_cap);
    try expectRefused(zerde.cbor, Timestamp, error.InvalidTimestamp, "\x78\x41" ++ past);
    // In chunks of an indefinite text.
    try expectRead(zerde.cbor, Timestamp, whole, "\x7f\x78\x40" ++ at_cap ++ "\xff");
    try expectRefused(zerde.cbor, Timestamp, error.InvalidTimestamp, "\x7f\x78\x40" ++ at_cap ++ "\x61Z\xff");
    try expectRead(zerde.msgpack, Timestamp, whole, "\xd9\x40" ++ at_cap);
    try expectRefused(zerde.msgpack, Timestamp, error.InvalidTimestamp, "\xd9\x41" ++ past);
    try expectRead(zerde.yaml, At, .{ .at = whole }, "at: " ++ at_cap ++ "\n");
    try expectRefused(zerde.yaml, At, error.InvalidTimestamp, "at: " ++ past ++ "\n");
    try expectRead(zerde.zon, At, .{ .at = whole }, ".{ .at = \"" ++ at_cap ++ "\" }");
    try expectRefused(zerde.zon, At, error.InvalidTimestamp, ".{ .at = \"" ++ past ++ "\" }");
}

test "what a read refuses of the native forms" {
    // CBOR: tag 0 around no text, another tag, tag 1 around no number, a float that is no time.
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedType, &hex("c000"));
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedTag, &hex("c200"));
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedTag, &hex("c1c100"));
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedType, &hex("c16161"));
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedType, &hex("c1f6"));
    try expectRefused(zerde.cbor, Timestamp, error.UnexpectedType, &hex("1a6b2d71dc"));
    try expectRefused(zerde.cbor, Timestamp, error.InvalidTimestamp, &hex("c1f97e00"));
    try expectRefused(zerde.cbor, Timestamp, error.InvalidTimestamp, &hex("c1f97c00"));
    try expectRefused(zerde.cbor, Timestamp, error.TimestampOutOfRange, &hex("c11b8000000000000000"));
    try expectRefused(zerde.cbor, Timestamp, error.TimestampOutOfRange, &hex("c13b8000000000000000"));
    try expectRefused(zerde.cbor, Timestamp, error.TimestampOutOfRange, &hex("c1fb43e0000000000000"));
    try expectRefused(zerde.cbor, Timestamp, error.TimestampOutOfRange, &hex("c1fbc3e0000000000001"));
    try expectRead(zerde.cbor, Timestamp, .{ .nanoseconds = -std.time.ns_per_s }, &hex("c120"));
    // A self-described tag around any of them is read through, and nothing else.
    try expectRead(zerde.cbor, Timestamp, whole, &hex("d9d9f7c11a6b2d71dc"));
    try expectRead(zerde.cbor, Maybe, .{ .at = whole }, &hex("a1626174d9d9f7c11a6b2d71dc"));

    // MessagePack: a length that is none of the three, too many nanoseconds, another extension.
    try expectRefused(zerde.msgpack, Timestamp, error.InvalidTimestamp, &hex("d5ff0000"));
    try expectRefused(zerde.msgpack, Timestamp, error.InvalidTimestamp, &hex("c705ff0000000000"));
    try expectRefused(zerde.msgpack, Timestamp, error.InvalidTimestamp, &hex("d7ffee6b280000000000"));
    try expectRefused(zerde.msgpack, Timestamp, error.InvalidTimestamp, &hex("c70cff3b9aca000000000000000000"));
    try expectRefused(zerde.msgpack, Timestamp, error.UnexpectedType, &hex("d60100000000"));
    try expectRefused(zerde.msgpack, Timestamp, error.UnexpectedType, &hex("00"));
    try expectRefused(zerde.msgpack, Timestamp, error.UnexpectedToken, &hex("c1"));
    // The data may stand behind a longer head than its length needs.
    try expectRead(zerde.msgpack, Timestamp, whole, &hex("c80004ff6b2d71dc"));

    // BSON: an element of another type.
    try expectRefused(zerde.bson, At, error.UnexpectedType, &hex("0d000000106174000000000000"));
    try expectRefused(zerde.bson, struct { at: u64 }, error.UnexpectedType, &hex("11000000096174000000000000000000" ++ "00"));
    try expectRefused(zerde.bson, struct { at: ?u64 }, error.UnsupportedBsonType, &hex("11000000096174000000000000000000" ++ "00"));
}

test "a strict CBOR read takes the written text alone, whole and in chunks" {
    const read = support.chunk_read;
    try support.expectChunked(At, .{}, read, .{ .at = half });
    try support.expectChunked(Maybe, .{}, read, .{ .at = half });
    try support.expectChunked(Maybe, .{}, read, .{ .at = null });
    try support.expectChunked([]const Timestamp, .{}, read, &.{ half, whole, .{ .nanoseconds = -1 } });
    inline for (.{
        .{ error.NonDeterministicEncoding, "\x78\x19" ++ "2026-12-24T20:26:20+01:00" },
        .{ error.NonDeterministicEncoding, "\x78\x18" ++ "2026-12-24T19:26:20.500Z" },
        .{ error.NonDeterministicEncoding, "\x74" ++ "2026-12-24t19:26:20Z" },
        .{ error.NonDeterministicEncoding, "\x78\x19" ++ "0000-01-01T00:00:00+00:01" },
        .{ error.NonDeterministicEncoding, "\x78\x40" ++ "2026-12-24T19:26:20." ++ @as([43]u8, @splat('0')) ++ "Z" },
        .{ error.InvalidTimestamp, "\x74" ++ "2026-13-24T19:26:20Z" },
        .{ error.NonDeterministicEncoding, "\x78\x1f" ++ "2026-12-24T19:26:20.0000000001Z" },
        .{ error.UnexpectedTag, "\xc1\x00" },
        .{ error.UnexpectedType, "\x00" },
        .{ error.InvalidUtf8, "\x74" ++ "2026-12-24T19:26:20\xff" },
    }) |case| try support.expectRefusedInChunks(Timestamp, .{}, read, case[0], case[1]);
}

test "a resumable write puts a time out whole, and the wire layout holds it" {
    const T = struct {
        at: Timestamp,
        many: []const Timestamp,
        maybe: ?Timestamp,

        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .many = .{ .max_len = 2 } } };
    };
    const value: T = .{ .at = half, .many = &.{ whole, .{ .nanoseconds = -1 } }, .maybe = whole };
    try support.expectWindows(zerde.json, T, value, .{}, .{});
    try support.expectWindows(zerde.cbor, T, value, .{}, .{});
    try support.expectWindows(zerde.cbor, T, value, .{}, .{ .deterministic = true });

    try std.testing.expectEqual(zerde.reflect.Kind.timestamp, zerde.reflect.kindOf(Timestamp));
    const W = zerde.wire.Wire(Timestamp);
    // A 64-bit integer is aligned to 4 bytes on 32-bit x86 and to 8 elsewhere.
    try std.testing.expectEqual(@sizeOf(extern struct { seconds: i64, nanoseconds: u32 }), @sizeOf(W));
    _ = try support.expectWireChunks(T, .{}, support.chunk_read, value);

    var region: support.Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const w = try zerde.wire.toWire(T, arena.allocator(), region.base(), value);
    try std.testing.expectEqual(@as(i64, -1), (try region.memory().listOf(W, w.many))[1].seconds);
    try std.testing.expectEqual(@as(u32, 999_999_999), (try region.memory().listOf(W, w.many))[1].nanoseconds);
    var plain: std.heap.ArenaAllocator = .init(allocator);
    defer plain.deinit();
    try std.testing.expectEqualDeep(value, try zerde.wire.fromWire(T, null, plain.allocator(), region.memory(), w));
    var wrong = w;
    wrong.at.nanoseconds = 1_000_000_000;
    try std.testing.expectError(error.InvalidTimestamp, zerde.wire.fromWire(T, null, plain.allocator(), region.memory(), wrong));
    try std.testing.expectError(error.TimestampOutOfRange, zerde.wire.toWire(Timestamp, plain.allocator(), region.base(), .{ .nanoseconds = std.math.maxInt(i96) }));
}

test "a diagnostic of a time names a text" {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWithDiagnostics(zerde.cbor, At, allocator, "\xa1\x62at\x01", &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail.type_mismatch.expected.contains(.string));
    try std.testing.expect(diagnostic.detail.type_mismatch.expected.contains(.tag));
    try std.testing.expect(!diagnostic.detail.type_mismatch.expected.contains(.object));
}

test "a float of a time meets the float options of a CBOR read" {
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Timestamp, allocator, &hex("c1f97e00"), .{}, .{ .refuse_non_finite = true }));
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Timestamp, allocator, &hex("c1f98000"), .{}, .{ .refuse_negative_zero = true }));
}

test "a strict read refuses a tag before an optional time" {
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.parseSliceWith(Maybe, allocator, &hex("a1626174c11a6b2d71dc"), .{}, strict));
}

test "an optional of an item of the format's own takes the item, and null behind tag 55799" {
    try expectRead(zerde.cbor, Maybe, .{ .at = null }, &hex("a1626174d9d9f7f6"));
    // A tagged item has no kind, which an optional Raw needs none of.
    const Raw = struct { item: ?zerde.cbor.Raw };
    try expectRead(zerde.cbor, Raw, .{ .item = .{ .bytes = &hex("c11a6b2d71dc") } }, &hex("a1646974656dc11a6b2d71dc"));
}

test "a BSON text is a time too" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.bson, &out.writer, struct { at: []const u8 }{ .at = "2026-12-24T19:26:20Z" });
    try expectRead(zerde.bson, At, .{ .at = whole }, out.written());
}

// ---- TOML date-times --------------------------------------------------------------------------------------------------

const Local = zerde.toml.Local;

test "the date-times that toml-rs writes" {
    // toml 1.2.3+spec-1.1.0 (Rust): toml::to_string of a table with the Datetime values parsed from "2026-12-24T19:26:20.5Z",
    // "2026-12-24T20:26:20+01:00", "2026-12-24T19:26:20", "2026-12-24" and "19:26:20.000000001".
    const input = "date = 2026-12-24\nlocal = 2026-12-24T19:26:20\noffset = 2026-12-24T19:26:20.5Z\ntime = 19:26:20.000000001\nzoned = 2026-12-24T20:26:20+01:00\n";
    const T = struct { offset: Timestamp, zoned: Timestamp, local: Local, date: Local, time: Local };
    try expectRead(zerde.toml, T, .{
        .offset = half,
        .zoned = whole,
        .local = .{ .text = "2026-12-24T19:26:20" },
        .date = .{ .text = "2026-12-24" },
        .time = .{ .text = "19:26:20.000000001" },
    }, input);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, T{ .offset = half, .zoned = whole, .local = .{ .text = "2026-12-24T19:26:20" }, .date = .{ .text = "2026-12-24" }, .time = .{ .text = "19:26:20.000000001" } });
    try std.testing.expectEqualStrings("offset = 2026-12-24T19:26:20.5Z\nzoned = 2026-12-24T19:26:20Z\nlocal = 2026-12-24T19:26:20\ndate = 2026-12-24\ntime = 19:26:20.000000001\n", out.written());
}

test "TOML has rules of its own for a date-time" {
    // TOML 1.1: a space for the T, lower case, no seconds, and more digits than nine, which are cut off at any length.
    for ([_][]const u8{
        "at = 2026-12-24 19:26:20.5Z",
        "at = 2026-12-24t19:26:20.500z",
        "at = 2026-12-24T19:26:20.5000000009Z",
        "at = 2026-12-24T19:26:20.500000000" ++ &@as([80]u8, @splat('1')) ++ "+00:00",
        "at = 2026-12-24T21:56:20.5+02:30",
        "at=2026-12-24T19:26:20.5Z # a comment",
        "at = 2026-12-24T19:26:20.5Z\n",
    }) |input| try expectRead(zerde.toml, At, .{ .at = half }, input);
    try expectRead(zerde.toml, At, .{ .at = .{ .nanoseconds = 1_798_140_360 * std.time.ns_per_s } }, "at = 2026-12-24T19:26Z");
    try expectRead(zerde.toml, At, .{ .at = .{ .nanoseconds = 1_798_140_360 * std.time.ns_per_s } }, "at = 2026-12-24 20:26+01:00");
    // A text is a time too, by the rules of the text.
    try expectRead(zerde.toml, At, .{ .at = half }, "at = \"2026-12-24T19:26:20.5Z\"");
    try expectRefused(zerde.toml, At, error.InexactTimestamp, "at = \"2026-12-24T19:26:20.5000000001Z\"");
    try expectRead(zerde.toml, Maybe, .{ .at = half }, "at = 2026-12-24T19:26:20.5Z");
    // A local time names no instant.
    for ([_][]const u8{ "at = 2026-12-24T19:26:20", "at = 2026-12-24", "at = 19:26:20" }) |input| try expectRefused(zerde.toml, At, error.UnexpectedType, input);
    try expectRefused(zerde.toml, At, error.InvalidTimestamp, "at = 2016-12-31T23:59:60Z");
    try expectRefused(zerde.toml, struct { at: Local }, error.UnexpectedType, "at = 2026-12-24T19:26:20Z");
    try expectRefused(zerde.toml, struct { at: Local }, error.UnexpectedType, "at = \"19:26:20\"");
    try expectRefused(zerde.toml, struct { at: []const u8 }, error.UnexpectedType, "at = 19:26:20");
    try expectRefused(zerde.toml, struct { at: u32 }, error.UnexpectedType, "at = 2026-12-24");
    // A space that no time stands behind ends a date.
    try expectRead(zerde.toml, struct { a: Local }, .{ .a = .{ .text = "2026-12-24" } }, "a = 2026-12-24 # 07:32");
    // A member that no field declares may be any date, in an array and an inline table too.
    try expectRead(zerde.toml, struct { a: u8 }, .{ .a = 1 }, "d = [1979-05-27, 07:32, {t = 2016-12-31 23:59:60Z}]\na = 1\n");
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const input = "at = 19:26:20";
    const aliased = try zerde.toml.parseSliceAliased(struct { at: Local }, arena.allocator(), input);
    try std.testing.expectEqual(@intFromPtr(input) + 5, @intFromPtr(aliased.at.text.ptr));
}

test "a TOML date-time that is not one is refused" {
    for ([_][]const u8{
        "2026-13-24",                "2026-00-24",          "2026-02-29",                "2026-12-00",             "2026-12-32",
        "2026-1-24",                 "2026-12-24T",         "2026-12-24T19",             "2026-12-24T19:2",        "2026-12-24T24:00:00",
        "2026-12-24T19:60",          "2026-12-24T19:26:61", "2026-12-24T19:26:20.",      "2026-12-24T19:26:20+01", "2026-12-24T19:26:20+24:00",
        "2026-12-24T19:26:20+01:60", "19:26:",              "1:26:20",                   "19:2",                   "20a6-12-24",
        "2026/12/24",                "2026-12/24",          "2026-12-24T19:26:20+01-30", "+2026-12-24",            "-07:32:00",
    }) |time| {
        var buffer: [64]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "a = {s}\n", .{time});
        if (zerde.toml.parseSlice(struct {}, allocator, input)) |_| {
            std.debug.print("taken: {s}\n", .{time});
            return error.TestUnexpectedSuccess;
        } else |_| {}
    }
    for ([_][]const u8{ "a = 2026-12-24Z", "a = 19:26:20Z", "a = 2026-12-24T19:26:20 Z" }) |input| {
        try expectRefused(zerde.toml, struct {}, error.TrailingCharacters, input);
    }
    try expectRefused(zerde.toml, struct {}, error.InvalidTimestamp, "a = 2026-02-30");
}

test "a dynamic value keeps the date-times of TOML" {
    const input = "at = 2026-12-24T19:26:20.5Z\nday = 2026-12-24\n";
    var value = try zerde.value.parseSlice(zerde.toml, allocator, input);
    defer value.deinit(allocator);
    try std.testing.expectEqual(half.nanoseconds, value.object[0].value.timestamp.nanoseconds);
    try std.testing.expectEqualStrings("2026-12-24", value.object[1].value.native.toml.bytes);
    try std.testing.expect(value.eql(value));
    var other = try zerde.value.parseSlice(zerde.toml, allocator, "at = 2026-12-24T19:26:20.5Z\nday = 2026-12-25\n");
    defer other.deinit(allocator);
    try std.testing.expect(!value.eql(other));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serialize(zerde.toml, &out.writer, value);
    try std.testing.expectEqualStrings(input, out.written());
    try std.testing.expectError(error.NativeValue, zerde.value.serialize(zerde.yaml, &out.writer, value));
    for ([_][]const u8{ "", "2026-12-24Z", "2026-12-24T19:26:20Z", "2026-12-24 x", "a = 1", "\"19:26:20\"", "12345" }) |text_value| {
        var entries = [_]zerde.value.Entry{.{ .key = .{ .bytes = "a", .allocated = false }, .value = .{ .native = .{ .toml = .{ .bytes = text_value, .allocated = false } } } }};
        try std.testing.expectError(error.InvalidNative, zerde.value.serialize(zerde.toml, &out.writer, .{ .object = &entries }));
        try std.testing.expectError(error.InvalidNative, zerde.serialize(zerde.toml, &out.writer, struct { a: Local }{ .a = .{ .text = text_value } }));
    }
    // In a list too.
    out.clearRetainingCapacity();
    try zerde.serialize(zerde.toml, &out.writer, struct { a: []const Local, b: []const Timestamp }{ .a = &.{.{ .text = "07:32" }}, .b = &.{whole} });
    try std.testing.expectEqualStrings("a = [07:32]\nb = [2026-12-24T19:26:20Z]\n", out.written());
}

fn expectZeroPadding(times: []const zerde.wire.Timestamp) !void {
    for (times) |*time| {
        for (std.mem.asBytes(time)[@offsetOf(zerde.wire.Timestamp, "nanoseconds") + 4 ..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    }
}

test "the padding of a wire time is zero, however the layout was made" {
    const W = zerde.wire.Wire(Timestamp);
    const T = struct {
        many: []const Timestamp,

        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .many = .{ .max_len = 2 } } };
    };
    const value: T = .{ .many = &.{ whole, half } };
    const cfg = support.chunk_read;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    var region: support.Region = .{};
    // Whatever the memory held before.
    @memset(&region.bytes, 0xaa);
    const input = region.bytes[0..out.written().len];
    @memcpy(input, out.written());

    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..2048]);
    const decoded = try zerde.wire.decode(zerde.cbor, T, &arena, region.base(), input, .{}, cfg);
    try expectZeroPadding(try region.memory().listOf(W, decoded.many));

    var decoder: zerde.wire.Resumable(T, .{}, cfg) = undefined;
    decoder.init(region.bytes[2048..][0..zerde.wire.resumableRegionSizes(T, .{}, cfg).output], region.base());
    _ = try decoder.feed(input);
    try expectZeroPadding(try region.memory().listOf(W, (try decoder.finish()).value.many));

    var other = std.heap.FixedBufferAllocator.init(region.bytes[8192..]);
    const copied = try zerde.wire.toWire(T, other.allocator(), region.base(), value);
    try expectZeroPadding(try region.memory().listOf(W, copied.many));
}
