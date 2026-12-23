//! Typed-layer behaviour for the formats that carry untrusted bodies: CBOR and JSON.
//!
//! Each section is one guarantee: variable-length byte strings, unions, absent versus null,
//! strict integers, strict string types, UTF-8, number ranges, bounded nesting, deterministic
//! integer-key order, lenient well-formed input, and duplicate map keys.

const std = @import("std");
const zerde = @import("zerde");

const allocator = std.testing.allocator;

fn writeCbor(value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, serde_cfg, format_cfg);
    return out;
}

fn writeJson(value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, value, serde_cfg, format_cfg);
    return out;
}

fn expectCborBytes(expected: []const u8, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var out = try writeCbor(value, serde_cfg, format_cfg);
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

fn expectJsonText(expected: []const u8, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var out = try writeJson(value, serde_cfg, format_cfg);
    defer out.deinit();
    try std.testing.expectEqualStrings(expected, out.written());
}

fn cborRoundTrip(comptime T: type, value: T, comptime serde_cfg: anytype) !void {
    var out = try writeCbor(value, serde_cfg, .{});
    defer out.deinit();
    const decoded = try zerde.parseSliceWith(zerde.cbor, T, allocator, out.written(), serde_cfg, .{});
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualDeep(value, decoded);
}

/// `format_cfg` is the config of the read; the write takes its `bytes`.
fn jsonRoundTrip(comptime T: type, value: T, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var out = try writeJson(value, serde_cfg, .{ .bytes = comptime zerde.json.bytesEncoding(@TypeOf(format_cfg), format_cfg) });
    defer out.deinit();
    const decoded = try zerde.parseSliceWith(zerde.json, T, allocator, out.written(), serde_cfg, format_cfg);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualDeep(value, decoded);
}

fn expectCborError(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.cbor.parseSlice(T, allocator, input));
}

fn expectJsonError(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.json.parseSlice(T, allocator, input));
}

/// A struct that reads one known field and skips everything else.
const Probe = struct { a: ?u8 = null };
const Linked = struct { next: ?*const Linked = null };

// ---- 1. variable-length byte strings ---------------------------------------------------------

const Blob = struct { id: u8, data: zerde.ByteString };

test "ByteString is a CBOR byte string, not text" {
    const blob = Blob{ .id = 1, .data = .{ .bytes = "\xff\x00" } };
    try expectCborBytes(&.{ 0xbf, 0x62, 'i', 'd', 0x01, 0x64, 'd', 'a', 't', 'a', 0x42, 0xff, 0x00, 0xff }, blob, .{}, .{});
    try cborRoundTrip(Blob, blob, .{});
}

test "ByteString of any length round-trips, including empty and long" {
    const long: [300]u8 = @splat(0xa5);
    for ([_][]const u8{ "", "x", &long }) |bytes| {
        try cborRoundTrip(Blob, .{ .id = 9, .data = .{ .bytes = bytes } }, .{});
    }
}

test "ByteString is refused when the input holds text, and a text field when it holds bytes" {
    try expectCborError(Blob, error.UnexpectedType, &.{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'd', 'a', 't', 'a', 0x62, 'h', 'i' });
    try expectCborError(Name, error.UnexpectedType, &.{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x42, 'h', 'i' });
    const Fixed = struct { tag: [2]u8 };
    try expectCborError(Fixed, error.UnexpectedType, &.{ 0xa1, 0x63, 't', 'a', 'g', 0x62, 'h', 'i' });
}

test "a CBOR string literal is text like a slice, and u8 arrays are byte strings" {
    try expectCborBytes(&.{ 0x63, 'a', 'b', 'c' }, "abc", .{}, .{});
    try expectCborBytes(&.{ 0x63, 'a', 'b', 'c' }, "abc", .{}, .{ .deterministic = true });
    const s: []const u8 = "abc";
    try expectCborBytes(&.{ 0x63, 'a', 'b', 'c' }, s, .{}, .{});

    const arr = [3]u8{ 'a', 'b', 'c' };
    try expectCborBytes(&.{ 0x43, 'a', 'b', 'c' }, arr, .{}, .{});
    try expectCborBytes(&.{ 0x43, 'a', 'b', 'c' }, &arr, .{}, .{});
    const sentinel: [3:0]u8 = .{ 'a', 'b', 'c' };
    try expectCborBytes(&.{ 0x43, 'a', 'b', 'c' }, sentinel, .{}, .{});

    try std.testing.expectError(error.InvalidUtf8, writeCbor("\xff", .{}, .{}));
}

test "a CBOR string literal field writes as text in a resumable write" {
    const Lit = struct { name: *const [3:0]u8 };
    try expectCborBytes(&.{ 0xbf, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'b', 'c', 0xff }, Lit{ .name = "abc" }, .{}, .{});
    try expectWindows(zerde.cbor, Lit, .{ .name = "abc" }, .{}, .{});
}

test "a CBOR string literal reads back as text" {
    const Named = struct { name: *const [3:0]u8 };
    var out = try writeCbor(Named{ .name = "abc" }, .{}, .{});
    defer out.deinit();
    const decoded = try zerde.parseSlice(zerde.cbor, struct { name: []const u8 }, allocator, out.written());
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("abc", decoded.name);
    try cborRoundTrip([]const u8, "abc", .{});
    try cborRoundTrip([3]u8, .{ 'a', 'b', 'c' }, .{});
}

test "MessagePack keeps writing a string literal as its u8 array" {
    var literal: std.Io.Writer.Allocating = .init(allocator);
    defer literal.deinit();
    try zerde.serialize(zerde.msgpack, &literal.writer, "abc");
    var array: std.Io.Writer.Allocating = .init(allocator);
    defer array.deinit();
    try zerde.serialize(zerde.msgpack, &array.writer, [3]u8{ 'a', 'b', 'c' });
    try std.testing.expectEqualSlices(u8, array.written(), literal.written());
}

test "ByteString nests in arrays, optionals and unions" {
    const Holder = struct { items: []const zerde.ByteString, maybe: ?zerde.ByteString };
    const items = [_]zerde.ByteString{ .{ .bytes = "\x00" }, .{ .bytes = "\xff\xfe" } };
    try cborRoundTrip(Holder, .{ .items = &items, .maybe = .{ .bytes = "z" } }, .{});
    try cborRoundTrip(Holder, .{ .items = &items, .maybe = null }, .{});
}

test "ByteString in JSON follows the configured encoding" {
    const blob = Blob{ .id = 1, .data = .{ .bytes = "\xff\x00" } };
    try expectJsonText("{\"id\":1,\"data\":\"/wA=\"}", blob, .{}, .{ .bytes = .base64 });
    try jsonRoundTrip(Blob, blob, .{}, zerde.json.ReadConfig{ .bytes = .base64 });
    try expectJsonText("{\"id\":1,\"data\":\"_wA\"}", blob, .{}, .{ .bytes = .base64url });
    try jsonRoundTrip(Blob, blob, .{}, zerde.json.ReadConfig{ .bytes = .base64url });
}

test "the raw-string JSON encoding refuses bytes that are not UTF-8" {
    const blob = Blob{ .id = 1, .data = .{ .bytes = "\xff\x00" } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, blob, .{}, .{}));
    try jsonRoundTrip(Blob, .{ .id = 2, .data = .{ .bytes = "plain" } }, .{}, .{});
}

test "ByteString parsed with an aliased slice borrows the input" {
    const input = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'd', 'a', 't', 'a', 0x42, 0xff, 0x00 };
    const blob = try zerde.cbor.parseSliceAliased(Blob, allocator, &input);
    try std.testing.expectEqualSlices(u8, "\xff\x00", blob.data.bytes);
    try std.testing.expect(@intFromPtr(blob.data.bytes.ptr) >= @intFromPtr(&input) and @intFromPtr(blob.data.bytes.ptr) < @intFromPtr(&input) + input.len);
}

// ---- 2. tagged unions, absent versus null ----------------------------------------------------

const Shape = union(enum) {
    empty,
    circle: u32,
    rect: struct { w: u16, h: u16 },
    label: []const u8,
    blob: zerde.ByteString,

    pub const serde = .{ .rename_all = .snake_case };
};

test "a union is its name, or a one-entry map of name and payload" {
    try expectCborBytes(&.{ 0x65, 'e', 'm', 'p', 't', 'y' }, Shape.empty, .{}, .{});
    try expectCborBytes(&.{ 0xa1, 0x66, 'c', 'i', 'r', 'c', 'l', 'e', 0x07 }, Shape{ .circle = 7 }, .{}, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xbf, 0x66, 'c', 'i', 'r', 'c', 'l', 'e', 0x07, 0xff }, Shape{ .circle = 7 }, .{}, .{});
    try expectJsonText("\"empty\"", Shape.empty, .{}, .{});
    try expectJsonText("{\"circle\":7}", Shape{ .circle = 7 }, .{}, .{});
    try expectJsonText("{\"rect\":{\"w\":2,\"h\":3}}", Shape{ .rect = .{ .w = 2, .h = 3 } }, .{}, .{});
}

test "every union variant round-trips in CBOR and JSON" {
    const shapes = [_]Shape{
        .empty,
        .{ .circle = 4_000_000_000 },
        .{ .rect = .{ .w = 65535, .h = 0 } },
        .{ .label = "round" },
        .{ .blob = .{ .bytes = "\x00\xff" } },
    };
    for (shapes) |shape| {
        try cborRoundTrip(Shape, shape, .{});
        try cborRoundTrip(Shape, shape, .{});
    }
    // A byte string has no JSON type; it needs an encoding.
    for (shapes) |shape| try jsonRoundTrip(Shape, shape, .{}, zerde.json.ReadConfig{ .bytes = .base64 });
}

test "a union inside a struct and an array" {
    const Holder = struct { first: Shape, rest: []const Shape };
    const rest = [_]Shape{ .empty, .{ .circle = 1 } };
    const value = Holder{ .first = .{ .label = "x" }, .rest = &rest };
    try cborRoundTrip(Holder, value, .{});
    try jsonRoundTrip(Holder, value, .{}, .{});
}

test "a union input must name one known variant and carry one entry" {
    try expectJsonError(Shape, error.InvalidEnumTag, "\"nope\"");
    try expectJsonError(Shape, error.InvalidEnumTag, "{\"nope\":1}");
    // A variant with a payload cannot be spelled as a bare name, nor one without as a map.
    try expectJsonError(Shape, error.InvalidEnumTag, "\"circle\"");
    try expectJsonError(Shape, error.InvalidEnumTag, "{\"empty\":null}");
    try expectJsonError(Shape, error.LengthMismatch, "{}");
    try expectJsonError(Shape, error.LengthMismatch, "{\"circle\":1,\"circle\":2}");
    try expectJsonError(Shape, error.LengthMismatch, "{\"circle\":1,\"label\":\"x\"}");
    try expectJsonError(Shape, error.UnexpectedType, "7");
    try expectCborError(Shape, error.LengthMismatch, &.{0xa0});
    try expectCborError(Shape, error.LengthMismatch, &.{ 0xa2, 0x66, 'c', 'i', 'r', 'c', 'l', 'e', 0x01, 0x65, 'l', 'a', 'b', 'e', 'l', 0x61, 'x' });
}

test "a union payload of the wrong type does not leak what was read" {
    try expectJsonError(Shape, error.InvalidNumber, "{\"circle\":\"seven\"}");
    try expectJsonError(Shape, error.LengthMismatch, "{\"label\":\"kept\",\"label\":\"again\"}");
}

const Policies = struct {
    must: ?u8,
    never_null: ?u8,
    plain: ?u8,

    pub const serde = .{ .fields = .{
        .must = .{ .optional = .nullable },
        .never_null = .{ .optional = .absent },
    } };
};

test "an optional field can be required but nullable" {
    const all_null = Policies{ .must = null, .never_null = null, .plain = null };
    // The nullable field is written as null even when the call omits nulls; the others are omitted.
    try expectJsonText("{\"must\":null}", all_null, .{ .omit_null_fields = true }, .{});
    try expectJsonText("{\"must\":null,\"plain\":null}", all_null, .{}, .{});

    try expectJsonError(Policies, error.MissingField, "{}");
    try expectJsonError(Policies, error.MissingField, "{\"never_null\":1}");
    const parsed = try zerde.json.parseSlice(Policies, allocator, "{\"must\":null}");
    try std.testing.expectEqual(Policies{ .must = null, .never_null = null, .plain = null }, parsed);
}

test "an optional field can be absent but not null" {
    try expectJsonError(Policies, error.UnexpectedType, "{\"must\":1,\"never_null\":null}");
    const parsed = try zerde.json.parseSlice(Policies, allocator, "{\"must\":1,\"never_null\":4,\"plain\":null}");
    try std.testing.expectEqual(Policies{ .must = 1, .never_null = 4, .plain = null }, parsed);
}

test "an optional policy holds in CBOR too" {
    try expectCborBytes(&.{ 0xa1, 0x64, 'm', 'u', 's', 't', 0xf6 }, Policies{ .must = null, .never_null = null, .plain = null }, .{ .omit_null_fields = true }, .{ .deterministic = true });
    try expectCborError(Policies, error.MissingField, &.{0xa0});
    try expectCborError(Policies, error.UnexpectedType, &.{ 0xa2, 0x64, 'm', 'u', 's', 't', 0x01, 0x6a, 'n', 'e', 'v', 'e', 'r', '_', 'n', 'u', 'l', 'l', 0xf6 });
}

const Patch = struct { end: ??u8 };

test "a nested optional field tells an absent field from null" {
    try expectJsonText("{}", Patch{ .end = null }, .{}, .{});
    try expectJsonText("{\"end\":null}", Patch{ .end = @as(?u8, null) }, .{}, .{});
    try expectJsonText("{\"end\":5}", Patch{ .end = 5 }, .{}, .{});
    try expectCborBytes(&.{0xa0}, Patch{ .end = null }, .{}, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xa1, 0x63, 'e', 'n', 'd', 0xf6 }, Patch{ .end = @as(?u8, null) }, .{}, .{ .deterministic = true });

    for ([_]Patch{ .{ .end = null }, .{ .end = @as(?u8, null) }, .{ .end = 5 } }) |patch| {
        try jsonRoundTrip(Patch, patch, .{}, .{});
        try cborRoundTrip(Patch, patch, .{});
    }
}

// ---- 3. strict integers ----------------------------------------------------------------------

test "an integer field refuses a float in CBOR, MessagePack, BSON, YAML and TOML, whole or not" {
    try expectCborError(u8, error.UnexpectedType, &.{ 0xf9, 0x3c, 0x00 }); // 1.0 as half
    try expectCborError(u8, error.UnexpectedType, &.{ 0xfa, 0x40, 0x00, 0x00, 0x00 }); // 2.0 as single
    try expectCborError(u64, error.UnexpectedType, &.{ 0xfb, 0x43, 0xf0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }); // 2^64 as double
    // Strict CBOR, the same: its encoding of 2.0 is the shortest float, which is still a float.
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(u8, allocator, &.{ 0xf9, 0x40, 0x00 }, .{}, .{ .mode = .strict }));
    const Count = struct { count: u8 };
    try std.testing.expectError(error.UnexpectedType, zerde.yaml.parseSlice(Count, allocator, "count: 2.0\n"));
    try std.testing.expectError(error.UnexpectedType, zerde.toml.parseSlice(Count, allocator, "count = 2.0\n"));
    var bson_out: std.Io.Writer.Allocating = .init(allocator);
    defer bson_out.deinit();
    try zerde.bson.serialize(&bson_out.writer, struct { count: f64 }{ .count = 2.0 });
    try std.testing.expectError(error.UnexpectedType, zerde.bson.parseSlice(Count, allocator, bson_out.written()));
}

test "a JSON integer field takes a whole number whatever its spelling" {
    try std.testing.expectEqual(@as(u8, 1), try zerde.json.parseSlice(u8, allocator, "1.0"));
    try std.testing.expectEqual(@as(u8, 100), try zerde.json.parseSlice(u8, allocator, "1e2"));
    try std.testing.expectEqual(@as(i8, -5), try zerde.json.parseSlice(i8, allocator, "-5.0"));
    try std.testing.expectEqual(@as(i64, 123), try zerde.json.parseSlice(i64, allocator, "12300e-2"));
    try expectJsonError(u8, error.UnexpectedType, "2.5");
    try expectJsonError(u64, error.IntegerOverflow, "1e300");
}

test "a float field still takes an integer" {
    try std.testing.expectEqual(@as(f64, 3), try zerde.cbor.parseSlice(f64, allocator, &.{0x03}));
    try std.testing.expectEqual(@as(f64, 3), try zerde.json.parseSlice(f64, allocator, "3"));
}

test "msgpack refuses a float for an integer field" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.msgpack.serialize(&out.writer, @as(f64, 1.0));
    try std.testing.expectError(error.UnexpectedType, zerde.msgpack.parseSlice(u8, allocator, out.written()));
}

// ---- 4. strings and byte strings are distinct --------------------------------------------------

test "chunked strings of the right type are read; mixed or nested chunks are refused" {
    const chunked = try zerde.cbor.parseSlice(zerde.ByteString, allocator, &.{ 0x5f, 0x41, 0x01, 0x42, 0x02, 0x03, 0xff });
    defer zerde.free(allocator, chunked);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, chunked.bytes);

    const text = try zerde.cbor.parseSlice([]const u8, allocator, &.{ 0x7f, 0x62, 'h', 'i', 0x61, '!', 0xff });
    defer zerde.free(allocator, text);
    try std.testing.expectEqualStrings("hi!", text);

    try expectCborError(zerde.ByteString, error.InvalidStringChunk, &.{ 0x5f, 0x61, 'a', 0xff });
    try expectCborError([]const u8, error.InvalidStringChunk, &.{ 0x7f, 0x41, 0x61, 0xff });
    try expectCborError([]const u8, error.InvalidStringChunk, &.{ 0x7f, 0x7f, 0xff, 0xff });
    try expectCborError([]const u8, error.UnexpectedEndOfInput, &.{ 0x7f, 0x61, 'a' });
}

// ---- 5. invalid UTF-8 is refused ---------------------------------------------------------------

const Name = struct { name: []const u8 };

test "CBOR text must be UTF-8, in a field, a key, a chunk and a skipped value" {
    try expectCborError(Name, error.InvalidUtf8, &.{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x62, 0xc3, 0x28 });
    try expectCborError(Probe, error.InvalidUtf8, &.{ 0xa1, 0x62, 0xc3, 0x28, 0x01 }); // an unknown key
    try expectCborError(Probe, error.InvalidUtf8, &.{ 0xa1, 0x61, 'x', 0x62, 0xff, 0xfe }); // a skipped value
    try expectCborError([]const u8, error.InvalidUtf8, &.{ 0x7f, 0x61, 0xc3, 0x61, 0xa9, 0xff }); // a code point split across chunks
    try expectCborError([]const u8, error.InvalidUtf8, &.{ 0x63, 0xed, 0xa0, 0x80 }); // a UTF-16 surrogate
    try expectCborError([]const u8, error.InvalidUtf8, &.{ 0x62, 0xc0, 0xaf }); // an overlong encoding
    // The same bytes are fine as a byte string.
    const bytes = try zerde.cbor.parseSlice(zerde.ByteString, allocator, &.{ 0x42, 0xc3, 0x28 });
    defer zerde.free(allocator, bytes);
}

test "JSON strings must be UTF-8, on every path" {
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"\xc3\x28\"}");
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"a\\n\xff\"}"); // after an escape
    try expectJsonError(Name, error.InvalidUtf8, "{\"name\":\"\\u0041\xed\xa0\x80\"}");
    try expectJsonError(Probe, error.InvalidUtf8, "{\"\xc3\x28\":1}"); // a key
    try expectJsonError(Probe, error.InvalidUtf8, "{\"x\":\"\xff\"}"); // a skipped value
    const ok = try zerde.json.parseSlice(Name, allocator, "{\"name\":\"h\xc3\xa9llo \\u00e9\"}");
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualStrings("h\xc3\xa9llo \xc3\xa9", ok.name);
}

// ---- 6. number ranges ------------------------------------------------------------------------

const Real = struct { v: f64 };
const Single = struct { v: f32 };

test "JSON refuses a number too large for its float type instead of making it infinity" {
    try expectJsonError(Real, error.FloatOutOfRange, "{\"v\":1e999}");
    try expectJsonError(Real, error.FloatOutOfRange, "{\"v\":-1e999}");
    try expectJsonError(Single, error.FloatOutOfRange, "{\"v\":1e39}");
    try expectJsonError(Single, error.FloatOutOfRange, "{\"v\":1" ++ @as([40]u8, @splat('0')) ++ "}");
    const near = try zerde.json.parseSlice(Single, allocator, "{\"v\":3.4e38}");
    try std.testing.expectEqual(@as(f32, 3.4e38), near.v);
    // Too small rounds to zero: precision RFC 8259 §6 allows an implementation to lose.
    const tiny = try zerde.json.parseSlice(Real, allocator, "{\"v\":1e-999}");
    try std.testing.expectEqual(@as(f64, 0), tiny.v);
    // A dynamic value cannot hold it either.
    try std.testing.expectError(error.FloatOutOfRange, zerde.value.parseSlice(zerde.json, allocator, "[1e999]"));
}

test "JSON skips a number it cannot represent" {
    // Well-formed JSON in a field nobody reads is not an error.
    const probe = try zerde.json.parseSlice(Probe, allocator, "{\"x\":1e999,\"y\":" ++ @as([60]u8, @splat('9')) ++ ",\"a\":3}");
    try std.testing.expectEqual(@as(?u8, 3), probe.a);
}

test "JSON does not write NaN or infinity" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonFiniteFloat, zerde.json.serialize(&out.writer, Real{ .v = std.math.nan(f64) }));
    try std.testing.expectError(error.NonFiniteFloat, zerde.json.serialize(&out.writer, Real{ .v = std.math.inf(f64) }));
    try std.testing.expectError(error.NonFiniteFloat, zerde.json.serialize(&out.writer, Real{ .v = -std.math.inf(f64) }));
}

test "CBOR carries NaN and infinity, as RFC 8949 §3.3 defines them" {
    const nan = try zerde.cbor.parseSlice(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x7e, 0x00 });
    try std.testing.expect(std.math.isNan(nan.v));
    const inf = try zerde.cbor.parseSlice(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x7c, 0x00 });
    try std.testing.expect(std.math.isInf(inf.v) and inf.v > 0);
    const single_inf = try zerde.cbor.parseSlice(Single, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0xfc, 0x00 });
    try std.testing.expect(std.math.isInf(single_inf.v) and single_inf.v < 0);
    try expectCborBytes(&.{ 0xa1, 0x61, 'v', 0xf9, 0x7e, 0x00 }, Real{ .v = std.math.nan(f64) }, .{}, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xa1, 0x61, 'v', 0xf9, 0x7c, 0x00 }, Real{ .v = std.math.inf(f64) }, .{}, .{ .deterministic = true });
}

test "CBOR refuses a finite double too large for a narrower float field" {
    // 1e300 as a double, into f32.
    try expectCborError(Single, error.FloatOutOfRange, &.{ 0xa1, 0x61, 'v', 0xfb, 0x7e, 0x37, 0xe4, 0x3c, 0x88, 0x00, 0x75, 0x9c });
    // 70000 does not fit a half-precision field either.
    try std.testing.expectError(error.FloatOutOfRange, zerde.cbor.parseSlice(f16, allocator, &.{ 0x1a, 0x00, 0x01, 0x11, 0x70 }));
}

// ---- 7. bounded nesting ----------------------------------------------------------------------

fn nestedCbor(depth: usize, open: u8) ![]u8 {
    // A map whose unknown field "x" holds `depth` nested containers around a 0.
    const input = try allocator.alloc(u8, 3 + depth + 1);
    input[0] = 0xa1;
    input[1] = 0x61;
    input[2] = 'x';
    @memset(input[3 .. 3 + depth], open);
    input[3 + depth] = 0x00;
    return input;
}

test "CBOR bounds the nesting of a skipped value" {
    // The map is one level, so 127 more is the most that fits in 128.
    const fits = try nestedCbor(127, 0x81);
    defer allocator.free(fits);
    _ = try zerde.cbor.parseSlice(Probe, allocator, fits);

    const too_deep = try nestedCbor(128, 0x81);
    defer allocator.free(too_deep);
    try expectCborError(Probe, error.CborNestingTooDeep, too_deep);

    const hostile = try nestedCbor(30_000, 0x81);
    defer allocator.free(hostile);
    try expectCborError(Probe, error.CborNestingTooDeep, hostile);
}

test "CBOR bounds nested maps and indefinite containers too" {
    const maps = try allocator.alloc(u8, 30_000 * 2 + 1);
    defer allocator.free(maps);
    for (0..30_000) |index| {
        maps[index * 2] = 0xa1;
        maps[index * 2 + 1] = 0x00;
    }
    maps[maps.len - 1] = 0x00;
    try expectCborError(Probe, error.CborNestingTooDeep, maps);

    const indefinite = try nestedCbor(30_000, 0x9f);
    defer allocator.free(indefinite);
    try expectCborError(Probe, error.CborNestingTooDeep, indefinite);

    // The typed container stack has the same bound.
    var linked: std.ArrayList(u8) = .empty;
    defer linked.deinit(allocator);
    for (0..30_000) |_| try linked.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'e', 'x', 't' });
    try linked.append(allocator, 0xa0);
    try expectCborError(Linked, error.CborNestingTooDeep, linked.items);
}

test "a run of tags is not nesting" {
    const tags = try allocator.alloc(u8, 100_000 + 4);
    defer allocator.free(tags);
    tags[0] = 0xa1;
    tags[1] = 0x61;
    tags[2] = 'x';
    @memset(tags[3 .. 3 + 100_000], 0xc1);
    tags[3 + 100_000] = 0x00;
    const probe = try zerde.cbor.parseSlice(Probe, allocator, tags);
    try std.testing.expectEqual(@as(?u8, null), probe.a);
}

test "JSON bounds nesting" {
    const depth_ok = 127;
    var buffer: [depth_ok * 2 + 16]u8 = undefined;
    var fits: std.Io.Writer = .fixed(&buffer);
    try fits.writeAll("{\"x\":");
    for (0..depth_ok) |_| try fits.writeByte('[');
    for (0..depth_ok) |_| try fits.writeByte(']');
    try fits.writeByte('}');
    _ = try zerde.json.parseSlice(Probe, allocator, fits.buffered());

    const hostile = try allocator.alloc(u8, 30_000 + 6);
    defer allocator.free(hostile);
    @memcpy(hostile[0..5], "{\"x\":");
    @memset(hostile[5 .. 5 + 30_000], '[');
    hostile[5 + 30_000] = '}';
    try expectJsonError(Probe, error.JsonNestingTooDeep, hostile);

    var one_more: [128 + 6 + 128]u8 = undefined;
    var over: std.Io.Writer = .fixed(&one_more);
    try over.writeAll("{\"x\":");
    for (0..128) |_| try over.writeByte('[');
    for (0..128) |_| try over.writeByte(']');
    try over.writeByte('}');
    try expectJsonError(Probe, error.JsonNestingTooDeep, over.buffered());
}

test "a length cannot claim more items than the input holds" {
    // An array of 4 billion `u16`s in eight bytes.
    try expectCborError([]const u16, error.UnexpectedEndOfInput, &.{ 0x9a, 0xff, 0xff, 0xff, 0xff, 0x01, 0x02, 0x03 });
    try expectCborError([]const u16, error.UnexpectedEndOfInput, &.{ 0x9b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff });
    // A map of 2^31 pairs; each takes two bytes at least.
    try expectCborError(Probe, error.UnexpectedEndOfInput, &.{ 0xba, 0x80, 0x00, 0x00, 0x00, 0x01, 0x02 });
    // Exactly as many items as bytes is accepted.
    const ok = try zerde.cbor.parseSlice([]const u16, allocator, &.{ 0x83, 0x01, 0x02, 0x03 });
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, ok);
}

// ---- 8. deterministic key order for integer and mixed keys --------------------------------------

const Keyed = struct {
    f: u8,
    e: u8,
    d: u8,
    c: u8,
    b: u8,
    a: u8,

    pub const serde = .{ .fields = .{
        .a = .{ .key = 1 },
        .b = .{ .key = -1 },
        .c = .{ .key = 24 },
        .d = .{ .key = 256 },
        .e = .{ .rename = "a" },
        .f = .{ .rename = "bb" },
    } };
};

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

// ---- 9. any well-formed input is read; output stays deterministic ------------------------------------

const Mixed = struct { big: u8, text: []const u8, ratio: f32, list: []const u16 };

test "non-minimal heads, other float widths, unsorted keys and indefinite lengths all read" {
    const input = [_]u8{
        0xd9, 0xd9, 0xf7, // self-described CBOR
        0xbf, // an indefinite map
        0x78, 0x04, 't', 'e', 'x', 't', // a key with a one-byte length it did not need
        0x7f, 0x62, 'h', 'i', 0x61, '!', 0xff, // a chunked string
        0x63, 'b', 'i', 'g', 0x19, 0x00, 0x05, // 5 in two bytes
        0x65, 'r', 'a', 't', 'i', 'o', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0, // 1.5 as a double
        0x64, 'l', 'i', 's', 't', 0x9f, 0x01, 0x1a, 0x00, 0x00, 0x00, 0x02, 0xff, // an indefinite array, 2 in four bytes
        0xff,
    };
    const decoded = try zerde.cbor.parseSlice(Mixed, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(u8, 5), decoded.big);
    try std.testing.expectEqualStrings("hi!", decoded.text);
    try std.testing.expectEqual(@as(f32, 1.5), decoded.ratio);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2 }, decoded.list);

    // Reading changes nothing about writing: the deterministic form is one byte string.
    try expectCborBytes(&.{
        0xa4,
        0x63,
        'b',
        'i',
        'g',
        0x05,
        0x64,
        'l',
        'i',
        's',
        't',
        0x82,
        0x01,
        0x02,
        0x64,
        't',
        'e',
        'x',
        't',
        0x63,
        'h',
        'i',
        '!',
        0x65,
        'r',
        'a',
        't',
        'i',
        'o',
        0xf9,
        0x3e,
        0x00,
    }, decoded, .{}, .{ .deterministic = true });
}

test "the same value in every legal spelling ends as one deterministic encoding" {
    const Pair = struct { n: i32, f: f64 };
    const spellings = [_][]const u8{
        &.{ 0xa2, 0x61, 'n', 0x20, 0x61, 'f', 0xf9, 0x3e, 0x00 },
        &.{ 0xa2, 0x61, 'f', 0xfa, 0x3f, 0xc0, 0x00, 0x00, 0x61, 'n', 0x38, 0x00 },
        &.{ 0xbf, 0x61, 'f', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0, 0x61, 'n', 0x3a, 0x00, 0x00, 0x00, 0x00, 0xff },
        &.{ 0xb8, 0x02, 0x61, 'n', 0x3b, 0, 0, 0, 0, 0, 0, 0, 0, 0x78, 0x01, 'f', 0xf9, 0x3e, 0x00 },
    };
    for (spellings) |spelling| {
        const decoded = try zerde.cbor.parseSlice(Pair, allocator, spelling);
        try std.testing.expectEqual(Pair{ .n = -1, .f = 1.5 }, decoded);
        try expectCborBytes(&.{ 0xa2, 0x61, 'f', 0xf9, 0x3e, 0x00, 0x61, 'n', 0x20 }, decoded, .{}, .{ .deterministic = true });
    }
}

test "CBOR refuses what is not well-formed" {
    try expectCborError(u8, error.InvalidAdditionalInfo, &.{0x1c}); // reserved additional information
    try expectCborError(u8, error.InvalidAdditionalInfo, &.{0x1f}); // an indefinite integer
    try expectCborError(Probe, error.InvalidAdditionalInfo, &.{ 0xa1, 0x61, 'x', 0xff }); // a break where a value belongs
    try expectCborError(Probe, error.InvalidAdditionalInfo, &.{ 0xbf, 0x61, 'x', 0xff }); // an indefinite map missing its last value
    try expectCborError(Probe, error.InvalidSimpleValue, &.{ 0xa1, 0x61, 'x', 0xf8, 0x10 }); // a two-byte spelling of a one-byte simple value
    try expectCborError(Probe, error.UnexpectedEndOfInput, &.{ 0xa1, 0x61, 'x' });
    try expectCborError(Probe, error.UnexpectedEndOfInput, &.{ 0xbf, 0x61, 'x', 0x01 });
    try expectCborError(u8, error.TrailingCharacters, &.{ 0x01, 0x02 });
    // A simple value of 32 or more is well-formed, and skipped.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xf8, 0x20 });
}

test "a tag other than self-described CBOR is not read through" {
    try expectCborError(Probe, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x05 }); // epoch time around the field
    try expectCborError(u32, error.UnexpectedTag, &.{ 0xc2, 0x41, 0x05 }); // a bignum
    const self_described = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xd9, 0xd9, 0xf7, 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x05 });
    try std.testing.expectEqual(@as(?u8, 5), self_described.a);
    // A skipped value may be tagged, however deeply.
    const skipped = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x61, 'x', 0xc1, 0x81, 0xc2, 0x41, 0x05, 0x61, 'a', 0x07 });
    try std.testing.expectEqual(@as(?u8, 7), skipped.a);
}

test "a lenient struct read takes a key through tag 55799, as a union read does" {
    const text_key = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try std.testing.expectEqual(@as(?u8, 5), text_key.a);
    const twice = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x06 });
    try std.testing.expectEqual(@as(?u8, 6), twice.a);
    const Labelled = struct {
        a: ?u8 = null,
        pub const serde = .{ .fields = .{ .a = .{ .key = 1 } } };
    };
    const integer_key = try zerde.cbor.parseSlice(Labelled, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x01, 0x07 });
    try std.testing.expectEqual(@as(?u8, 7), integer_key.a);
    // The key is the one it wraps, so it repeats an untagged key of the same text or bytes.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x41, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x02 });
    // The same holds in a skipped map and in a `Raw` item.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x41, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x01, 0x01, 0xd9, 0xd9, 0xf7, 0x81, 0x01, 0x02 });
    // Inside a key, as in an array or another tag, 55799 is dropped too.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x01, 0x01, 0x81, 0xd9, 0xd9, 0xf7, 0x01, 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0xc1, 0x61, 'x', 0x01, 0xc1, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectProfile(struct { r: zerde.cbor.Raw }, .{}, error.DuplicateField, &.{ 0xa1, 0x61, 'r', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    // The tag head is counted once: map, tag, key and value are four items.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x01 }, .{}, .{ .max_items = 4 });
    // An unknown key behind the tag goes to the extras under its text.
    const extras = try zerde.cbor.parseSlice(WithExtras, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0xd9, 0xd9, 0xf7, 0x61, 'z', 0x02 });
    defer zerde.free(allocator, extras);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0x02 }, extras.rest.bytes);
    const extras_twice = try zerde.cbor.parseSlice(WithExtras, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'z', 0x02 });
    defer zerde.free(allocator, extras_twice);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0x02 }, extras_twice.rest.bytes);
    // A strict read refuses the tag.
    try expectStrict(Probe, error.UnexpectedTag, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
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

// ---- refuse NaN and infinity ----------------------------------------------------------------

test "refuse_non_finite turns NaN and infinity into an error, wherever they are" {
    const refuse = .{ .refuse_non_finite = true };
    const nan_half = [_]u8{ 0xa1, 0x61, 'v', 0xf9, 0x7e, 0x00 };
    const inf_single = [_]u8{ 0xa1, 0x61, 'v', 0xfa, 0xff, 0x80, 0x00, 0x00 };
    const inf_double = [_]u8{ 0xa1, 0x61, 'v', 0xfb, 0x7f, 0xf0, 0, 0, 0, 0, 0, 0 };
    for ([_][]const u8{ &nan_half, &inf_single, &inf_double }) |input| {
        try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Real, allocator, input, .{}, refuse));
        // The default reads them.
        _ = try zerde.cbor.parseSliceWith(Real, allocator, input, .{}, .{});
    }
    // In a skipped value, in a skipped key, and in a dynamic value.
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x81, 0xf9, 0x7c, 0x00 }, .{}, refuse));
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xf9, 0x7e, 0x00, 0x01 }, .{}, refuse));
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0xf9, 0x7e, 0x00, 0x01 }, .{}, refuse));
    // Finite floats of every width are fine.
    const ok = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x3e, 0x00 }, .{}, refuse);
    try std.testing.expectEqual(@as(f64, 1.5), ok.v);
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xfa, 0x7f, 0x7f, 0xff, 0xff }, .{}, refuse);
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xfb, 0x7f, 0xef, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{}, refuse);
}

// ---- integer variant keys, integer enums ----------------------------------------------------------

const Op = union(enum) {
    ping,
    get: u32,
    put: struct { a: u8 },

    pub const serde = .{ .fields = .{
        .ping = .{ .key = 1 },
        .get = .{ .key = 2 },
        .put = .{ .key = 24 },
    } };
};

test "a union variant can have an integer key" {
    try expectCborBytes(&.{0x01}, Op{ .ping = {} }, .{}, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xa1, 0x02, 0x07 }, Op{ .get = 7 }, .{}, .{ .deterministic = true });
    try expectCborBytes(&.{ 0xa1, 0x18, 0x18, 0xa1, 0x61, 'a', 0x03 }, Op{ .put = .{ .a = 3 } }, .{}, .{ .deterministic = true });
    for ([_]Op{ .ping, .{ .get = 9 }, .{ .put = .{ .a = 1 } } }) |op| try cborRoundTrip(Op, op, .{});
    // Another spelling of the key (a longer head) reads the same.
    const decoded = try zerde.cbor.parseSlice(Op, allocator, &.{ 0xa1, 0x18, 0x02, 0x07 });
    try std.testing.expectEqual(Op{ .get = 7 }, decoded);
}

test "an integer-keyed union refuses a text key, an unknown number and a second entry" {
    try expectCborError(Op, error.InvalidEnumTag, &.{ 0xa1, 0x63, 'g', 'e', 't', 0x07 });
    try expectCborError(Op, error.InvalidEnumTag, &.{ 0xa1, 0x05, 0x07 });
    try expectCborError(Op, error.InvalidEnumTag, &.{0x05});
    try expectCborError(Op, error.LengthMismatch, &.{ 0xa2, 0x02, 0x07, 0x02, 0x08 });
    try expectCborError(Op, error.UnexpectedType, &.{ 0xa1, 0x41, 'x', 0x07 });
    try expectCborError(Op, error.UnexpectedType, &.{ 0xf9, 0x3c, 0x00 });
    // The payload keeps its own checks.
    try expectCborError(Op, error.UnexpectedType, &.{ 0xa1, 0x02, 0x61, 'x' });
}

test "text and integer variant keys can mix in one union" {
    const MixedKeys = union(enum) {
        a: u8,
        b: u8,
        pub const serde = .{ .fields = .{ .b = .{ .key = 5 } } };
    };
    try cborRoundTrip(MixedKeys, .{ .a = 1 }, .{});
    try cborRoundTrip(MixedKeys, .{ .b = 1 }, .{});
    // JSON has no integer keys; asking for one is a compile error, so only text unions reach it.
    try jsonRoundTrip(Shape, .{ .circle = 3 }, .{}, .{});
}

const Level = enum(u8) {
    low = 1,
    high = 9,
    pub const serde = .{ .enum_repr = .integer };
};

test "an enum can be written as its number" {
    const Holder = struct { level: Level };
    try expectCborBytes(&.{ 0xa1, 0x65, 'l', 'e', 'v', 'e', 'l', 0x09 }, Holder{ .level = .high }, .{}, .{ .deterministic = true });
    try expectJsonText("{\"level\":1}", Holder{ .level = .low }, .{}, .{});
    try cborRoundTrip(Holder, .{ .level = .high }, .{});
    try jsonRoundTrip(Holder, .{ .level = .low }, .{}, .{});
    // It reads only the number; an unknown number is not a level.
    try expectJsonError(Holder, error.UnexpectedType, "{\"level\":\"low\"}");
    try expectJsonError(Holder, error.InvalidEnumTag, "{\"level\":2}");
    // The call site can ask for it too, for an enum whose type says nothing.
    const Plain = enum(u8) { a = 3, b = 4 };
    try expectJsonText("4", Plain.b, .{ .enum_repr = .integer }, .{});
    try expectJsonText("\"b\"", Plain.b, .{}, .{});
    // The name form still reads either.
    const by_number = try zerde.json.parseSlice(Plain, allocator, "3");
    try std.testing.expectEqual(Plain.a, by_number);
}

// ---- strict mode and limits --------------------------------------------------------------------------

const strict = .{ .mode = .strict };

fn expectStrict(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.cbor.parseSliceWith(T, allocator, input, .{}, strict));
}

test "strict reads accept exactly what the deterministic writer writes" {
    inline for (.{
        Blob{ .id = 1, .data = .{ .bytes = "\xff\x00" } },
        Keyed{ .f = 6, .e = 5, .d = 4, .c = 3, .b = 2, .a = 1 },
        Real{ .v = 1.5 },
        Real{ .v = 1.1 },
        Real{ .v = 100000.0 },
        Real{ .v = -0.0 },
        Real{ .v = std.math.inf(f64) },
        Real{ .v = std.math.nan(f64) },
        Mixed{ .big = 200, .text = "hello", .ratio = 0.5, .list = &.{ 1, 300, 65535 } },
    }) |value| {
        const T = @TypeOf(value);
        var out = try writeCbor(value, .{}, .{ .deterministic = true });
        defer out.deinit();
        const decoded = try zerde.cbor.parseSliceWith(T, allocator, out.written(), .{}, strict);
        defer zerde.free(allocator, decoded);
        // And it is a fixed point: strict reading then writing gives the same bytes.
        try expectCborBytes(out.written(), decoded, .{}, .{ .deterministic = true });
    }
    // A union, a nested array and negative integers.
    var out = try writeCbor(Op{ .put = .{ .a = 3 } }, .{}, .{ .deterministic = true });
    defer out.deinit();
    _ = try zerde.cbor.parseSliceWith(Op, allocator, out.written(), .{}, strict);
    const nested = try zerde.cbor.parseSliceWith([]const []const i64, allocator, &.{ 0x82, 0x82, 0x20, 0x38, 0x64, 0x80 }, .{}, strict);
    defer zerde.free(allocator, nested);
}

test "strict refuses a head that is longer than it needs to be" {
    try expectStrict(u8, error.NonDeterministicEncoding, &.{ 0x18, 0x05 });
    try expectStrict(u32, error.NonDeterministicEncoding, &.{ 0x19, 0x00, 0xff });
    try expectStrict(u32, error.NonDeterministicEncoding, &.{ 0x1a, 0x00, 0x00, 0xff, 0xff });
    try expectStrict(u64, error.NonDeterministicEncoding, &.{ 0x1b, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff });
    try expectStrict(i8, error.NonDeterministicEncoding, &.{ 0x38, 0x05 });
    try expectStrict([]const u8, error.NonDeterministicEncoding, &.{ 0x78, 0x01, 'a' });
    try expectStrict([]const u16, error.NonDeterministicEncoding, &.{ 0x98, 0x01, 0x01 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xb8, 0x00 });
    // The shortest form of each width is fine.
    _ = try zerde.cbor.parseSliceWith(u8, allocator, &.{ 0x18, 0x18 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u16, allocator, &.{ 0x19, 0x01, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u32, allocator, &.{ 0x1a, 0x00, 0x01, 0x00, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u64, allocator, &.{ 0x1b, 0, 0, 0, 1, 0, 0, 0, 0 }, .{}, strict);
}

test "strict refuses indefinite lengths and tags" {
    try expectStrict([]const u16, error.NonDeterministicEncoding, &.{ 0x9f, 0x01, 0xff });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xbf, 0xff });
    try expectStrict([]const u8, error.NonDeterministicEncoding, &.{ 0x7f, 0x61, 'a', 0xff });
    try expectStrict(zerde.ByteString, error.NonDeterministicEncoding, &.{ 0x5f, 0x41, 0x01, 0xff });
    try expectStrict(u8, error.UnexpectedTag, &.{ 0xc1, 0x05 });
    try expectStrict(u8, error.UnexpectedTag, &.{ 0xd9, 0xd9, 0xf7, 0x05 });
    try expectStrict(Probe, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x05 }); // a skipped value
    // Lenient takes all of them.
    _ = try zerde.cbor.parseSlice(u8, allocator, &.{ 0xd9, 0xd9, 0xf7, 0x05 });
}

test "strict refuses a float that is not in its shortest width" {
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x3f, 0xc0, 0x00, 0x00 }); // 1.5 as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 }); // 1.5 as double
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0 }); // 1.0 as double
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x7f, 0x80, 0x00, 0x00 }); // infinity as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x7f, 0xc0, 0x00, 0x00 }); // NaN as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xf9, 0x7e, 0x01 }); // a NaN with a payload
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xf9, 0xfe, 0x00 }); // a NaN with a sign
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa1, 0x61, 'x', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 }); // skipped
    // A value that needs the width it has is fine.
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xfb, 0x3f, 0xf1, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9a }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xf9, 0x80, 0x00 }, .{}, strict);
    // Lenient takes the long spellings.
    _ = try zerde.cbor.parseSlice(f64, allocator, &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 });
}

test "strict needs map keys in ascending order of their encoded bytes, with none repeated" {
    // "b" before "a"; and a longer key before a shorter one.
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x62, 'a', 'a', 0x00, 0x61, 'z', 0x00 });
    try expectStrict(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x02, 0x00, 0x01, 0x00 }); // integer keys
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x20, 0x00, 0x01, 0x00 }); // -1 sorts after 1
    // In a skipped value.
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'x', 0x00, 0x61, 'a', 0x01 });
    // Ascending is fine, mixing types as the major types sort.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa3, 0x01, 0x00, 0x20, 0x00, 0x61, 'x', 0x00 }, .{}, strict);
    // Lenient takes any order.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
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

// ---- canonicalizeInto, the deterministic form into caller buffers ------------------------------------------------

/// `canonicalizeInto` with buffers of exactly the sizes it documents, and `canonicalize` to compare with.
fn expectCanonicalInto(input: []const u8) !void {
    const expected = try zerde.cbor.canonicalize(allocator, input);
    defer allocator.free(expected);
    var dst: [4096]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(64)]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(dst[0..input.len], &scratch, input);
    try std.testing.expectEqualSlices(u8, expected, got);
    // And it is what a strict read takes, which is its point.
    var again = try zerde.cbor.pullReader(allocator, got, strict);
    defer again.deinit();
    while (try again.next()) |_| {}
    try again.finish();
}

fn canonicalError(expected: anyerror, input: []const u8) !void {
    var dst: [4096]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(64)]u8 = undefined;
    try std.testing.expectError(expected, zerde.cbor.canonicalizeInto(dst[0..@min(input.len, dst.len)], &scratch, input));
}

test "canonicalizeInto gives what canonicalize gives, for items in every spelling" {
    // Scalars: non-minimal heads, floats in every width, simple values.
    try expectCanonicalInto(&.{ 0x18, 0x05 });
    try expectCanonicalInto(&.{ 0x19, 0x00, 0x20 });
    try expectCanonicalInto(&.{ 0x3b, 0, 0, 0, 0, 0, 0, 0, 0x04 });
    try expectCanonicalInto(&.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 });
    try expectCanonicalInto(&.{ 0xfa, 0x7f, 0xc0, 0, 0 });
    try expectCanonicalInto(&.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 });
    try expectCanonicalInto(&.{0xf6});
    // A simple value in two bytes stays; the pull reader has no event for it, so only the form is compared.
    var simple: [4]u8 = undefined;
    var none: [8]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0xff }, try zerde.cbor.canonicalizeInto(&simple, &none, &.{ 0xf8, 0xff }));
    // Strings in chunks, and the empty ones.
    try expectCanonicalInto(&.{ 0x7f, 0x61, 'a', 0x60, 0x62, 'b', 'c', 0xff });
    try expectCanonicalInto(&.{ 0x5f, 0x41, 1, 0x40, 0x42, 2, 3, 0xff });
    try expectCanonicalInto(&.{ 0x7f, 0xff });
    // An indefinite array and map nested in a definite one, keys in a scrambled order and in mixed spellings.
    try expectCanonicalInto(&.{ 0x9f, 0xbf, 0x62, 'b', 'b', 0x01, 0x61, 'z', 0x02, 0x18, 0x07, 0x03, 0x01, 0x04, 0x7f, 0x61, 'k', 0xff, 0x05, 0xff, 0xa1, 0x41, 0x61, 0x80, 0xff });
    try expectCanonicalInto(&.{ 0xa3, 0x61, 'b', 0x01, 0x20, 0x02, 0x0a, 0x03 });
    try expectCanonicalInto(&.{ 0xa4, 0xf5, 0x00, 0xf4, 0x01, 0xf6, 0x02, 0xf9, 0x3c, 0x00, 0x03 });
    // Keys that differ only in a long common prefix, and one that is a prefix of another.
    try expectCanonicalInto(&.{ 0xa3, 0x63, 'a', 'b', 'd', 0x00, 0x63, 'a', 'b', 'c', 0x01, 0x62, 'a', 'b', 0x02 });
    // The same key spelled chunked and plain is one key; chunked keys in two spellings of different strings are two.
    try expectCanonicalInto(&.{ 0xa2, 0x7f, 0x61, 'a', 0x61, 'c', 0xff, 0x00, 0x7f, 0x62, 'a', 'b', 0xff, 0x01 });
    // A float key beside an integer key, and 0.0 and 1.0 in different widths.
    try expectCanonicalInto(&.{ 0xa3, 0xfa, 0x3f, 0x80, 0, 0, 0x00, 0xf9, 0x00, 0x00, 0x01, 0x01, 0x02 });
    // Real items: the corpus files, written with indefinite maps in declaration order, come out in the deterministic form.
    inline for (.{ "object_nested.cbor", "object_array.cbor", "object_integer_keys.cbor", "mixed_scalars.cbor", "union_struct_payload.cbor", "object_optional_patch_value.cbor", "float.cbor" }) |name| {
        try expectCanonicalInto(@embedFile("corpus/cbor/" ++ name));
    }
}

test "canonicalizeInto moves the items of an indefinite array up when their count needs a longer head" {
    // 30 items: a head of two bytes; 300: three. Nested, so the inner shift happens inside the outer one.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.append(allocator, 0x9f);
    for (0..30) |index| try input.append(allocator, @intCast(index % 20));
    try input.append(allocator, 0x9f);
    for (0..300) |_| try input.append(allocator, 0x01);
    try input.appendSlice(allocator, &.{ 0xff, 0xff });
    const expected = try zerde.cbor.canonicalize(allocator, input.items);
    defer allocator.free(expected);
    var dst: [1024]u8 = undefined;
    var scratch: [8]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(&dst, &scratch, input.items);
    try std.testing.expectEqualSlices(u8, expected, got);
    try std.testing.expectEqual(@as(u8, 0x98), got[0]);
    try std.testing.expectEqual(@as(u8, 31), got[1]);
    // The head of the inner array is three bytes (0x99 and 300).
    try std.testing.expectEqualSlices(u8, &.{ 0x99, 0x01, 0x2c }, got[2 + 30 ..][0..3]);
    // Not enough room for the move is an error and not an overrun.
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0 .. expected.len - 1], &scratch, input.items));
}

test "canonicalizeInto refuses what canonicalize refuses, and a map key that is an array or a map" {
    try canonicalError(error.UnexpectedTag, &.{ 0xc1, 0x01 });
    try canonicalError(error.UnexpectedTag, &.{ 0xa1, 0x01, 0xc1, 0x01 });
    try canonicalError(error.InvalidUtf8, &.{ 0x62, 0xc3, 0x28 });
    try canonicalError(error.InvalidUtf8, &.{ 0xa1, 0x62, 0xc3, 0x28, 0x00 });
    try canonicalError(error.InvalidUtf8, &.{ 0x7f, 0x61, 'a', 0x61, 0xff, 0xff });
    try canonicalError(error.InvalidStringChunk, &.{ 0x7f, 0x41, 'a', 0xff });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0x82, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0xa1, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0x9f, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0xb9, 0xff, 0xff });
    try canonicalError(error.TrailingCharacters, &.{ 0x01, 0x02 });
    try canonicalError(error.InvalidSimpleValue, &.{ 0xf8, 0x10 });
    try canonicalError(error.InvalidAdditionalInfo, &.{0x1c});
    // A key that is an array or a map, or a tag.
    try canonicalError(error.UnexpectedType, &.{ 0xa1, 0x81, 0x01, 0x00 });
    try canonicalError(error.UnexpectedType, &.{ 0xa1, 0xa0, 0x00 });
    try canonicalError(error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x01, 0x00 });
    // Nesting: 128 containers is the most, a 129th is refused.
    var deep: [300]u8 = undefined;
    @memset(deep[0..128], 0x81);
    deep[128] = 0x01;
    var dst: [300]u8 = undefined;
    var scratch: [8]u8 = undefined;
    _ = try zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..129]);
    @memset(deep[0..129], 0x81);
    deep[129] = 0x01;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..130]));
    // A map as the 129th container, under arrays: only the map's own check can refuse it.
    @memset(deep[0..128], 0x81);
    deep[128] = 0xa0;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..129]));
    var maps: [300]u8 = undefined;
    for (0..129) |level| {
        maps[level * 2] = 0xa1;
        maps[level * 2 + 1] = 0x00;
    }
    maps[258] = 0x00;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, maps[0..259]));
}

test "canonicalizeInto finds a repeated key in any spelling, and 0.0 with -0.0, wherever they sort" {
    const E = error.DuplicateField;
    try canonicalError(E, &.{ 0xa2, 0x01, 0x00, 0x18, 0x01, 0x01 }); // 1 and 1 spelled in two ways
    try canonicalError(E, &.{ 0xa2, 0x61, 'a', 0x00, 0x7f, 0x61, 'a', 0xff, 0x01 }); // "a" and a chunked "a"
    try canonicalError(E, &.{ 0xa2, 0x42, 1, 2, 0x00, 0x5f, 0x41, 1, 0x41, 2, 0xff, 0x01 }); // h'0102' twice
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x3c, 0x00, 0x00, 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0, 0x01 }); // 1.0 in two widths
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x80, 0x00, 0x00 }); // 0.0 and -0.0
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xfb, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x00 });
    try canonicalError(E, &.{ 0xa3, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x00, 0x01, 0x00, 0xf9, 0x80, 0x00, 0x00 }); // with a key between
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x7e, 0x00, 0x00, 0xfa, 0x7f, 0xc0, 0x00, 0x00, 0x01 }); // NaN twice
    try canonicalError(E, &.{ 0xa1, 0x61, 'x', 0xa2, 0x01, 0x00, 0x01, 0x01 }); // in a value
    try canonicalError(E, &.{ 0x81, 0xbf, 0x00, 0x00, 0x00, 0x01, 0xff }); // in an indefinite map in an array
    // Different keys are fine: 0.0 alone, -0.0 alone, 1 and 1.0.
    try expectCanonicalInto(&.{ 0xa1, 0xf9, 0x80, 0x00, 0x00 });
    try expectCanonicalInto(&.{ 0xa2, 0x01, 0x00, 0xf9, 0x3c, 0x00, 0x01 });
    // And the same key in different maps.
    try expectCanonicalInto(&.{ 0x82, 0xa1, 0x01, 0x00, 0xa1, 0x01, 0x01 });
}

test "canonicalizeInto refuses an input its 32-bit offsets cannot name, before it reads any of it" {
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const byte: u8 = 1;
    // A slice of 4 GiB and a byte, over memory that is never touched.
    const huge = @as([*]const u8, @ptrCast(&byte))[0 .. @as(usize, std.math.maxInt(u32)) + 1];
    var dst: [1]u8 = undefined;
    var scratch: [8]u8 = undefined;
    try std.testing.expectError(error.InputTooLarge, zerde.cbor.canonicalizeInto(&dst, &scratch, huge));
}

test "canonicalizeInto allocates nothing, and says when its scratch or its output is too small" {
    // Nested maps hold their entries at once: 3 + 2 + 1.
    const input = [_]u8{ 0xa3, 0x03, 0xa2, 0x02, 0xa1, 0x01, 0x00, 0x00, 0x01, 0x01, 0x00, 0x02, 0x00 };
    var dst: [64]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(6)]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(&dst, &scratch, &input);
    const expected = try zerde.cbor.canonicalize(allocator, &input);
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, got);
    // The entries of a map and of the maps that hold it are counted together: five entries are not enough, six are.
    var small: [zerde.cbor.canonicalScratchSize(5)]u8 = undefined;
    try std.testing.expectError(error.OutOfMemory, zerde.cbor.canonicalizeInto(&dst, &small, &input));
    // A scratch that is not aligned still works, with the bytes the size function adds.
    var offset: [zerde.cbor.canonicalScratchSize(6) + 1]u8 align(8) = undefined;
    _ = try zerde.cbor.canonicalizeInto(&dst, offset[1..], &input);
    // The output is at most the input, so a buffer of the input's length is enough, and one byte short is not for a
    // map that is already deterministic.
    _ = try zerde.cbor.canonicalizeInto(dst[0..input.len], &scratch, &input);
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0 .. input.len - 1], &scratch, &input));
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0..0], &scratch, &.{0x01}));
    // Strings are copied once and checked: a long chunked one that is exactly the buffer.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.append(allocator, 0x7f);
    for (0..40) |_| try chunked.appendSlice(allocator, &.{ 0x65, 'h', 'e', 'l', 'l', 'o' });
    try chunked.append(allocator, 0xff);
    var big: [256]u8 = undefined;
    const joined = try zerde.cbor.canonicalizeInto(big[0..202], &scratch, chunked.items);
    try std.testing.expectEqual(@as(usize, 202), joined.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 200 }, joined[0..2]);
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(big[0..201], &scratch, chunked.items));
}

test "limits: depth, items and string length" {
    // Depth: a map holding an array holding an array is three levels.
    const three = [_]u8{ 0xa1, 0x61, 'x', 0x81, 0x81, 0x00 };
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &three, .{}, .{ .max_depth = 3 });
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Probe, allocator, &three, .{}, .{ .max_depth = 2 }));
    // Typed containers count the same way.
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith([]const []const u16, allocator, &.{ 0x81, 0x80 }, .{}, .{ .max_depth = 1 }));
    // The most the fixed stack holds is allowed: 127 arrays in a map is 128 containers, 128 is not.
    const fits = try nestedCbor(127, 0x81);
    defer allocator.free(fits);
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, fits, .{}, .{ .max_depth = 128 });
    const over = try nestedCbor(128, 0x81);
    defer allocator.free(over);
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Probe, allocator, over, .{}, .{ .max_depth = 128 }));

    // Items: the map, its key and its value are three.
    const two_pairs = [_]u8{ 0xa2, 0x61, 'x', 0x00, 0x61, 'y', 0x00 };
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &two_pairs, .{}, .{ .max_items = 5 });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &two_pairs, .{}, .{ .max_items = 4 }));
    // A skipped array's elements count, and a typed array's.
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x83, 0x01, 0x02, 0x03 }, .{}, .{ .max_items = 5 }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith([]const u16, allocator, &.{ 0x83, 0x01, 0x02, 0x03 }, .{}, .{ .max_items = 3 }));
    const sixteen = try zerde.cbor.parseSliceWith([]const u16, allocator, &.{ 0x83, 0x01, 0x02, 0x03 }, .{}, .{ .max_items = 4 });
    allocator.free(sixteen);

    // String length: text and bytes, definite and in chunks, and a skipped string.
    const Text = struct { s: []const u8 };
    const hi = [_]u8{ 0xa1, 0x61, 's', 0x62, 'h', 'i' };
    const text = try zerde.cbor.parseSliceWith(Text, allocator, &hi, .{}, .{ .max_string_len = 2 });
    allocator.free(text.s);
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Text, allocator, &hi, .{}, .{ .max_string_len = 1 }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &.{ 0x43, 1, 2, 3 }, .{}, .{ .max_string_len = 2 }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith([]const u8, allocator, &.{ 0x7f, 0x62, 'h', 'i', 0x62, 'h', 'i', 0xff }, .{}, .{ .max_string_len = 3 }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x43, 1, 2, 3 }, .{}, .{ .max_string_len = 2 }));
    // A key is a string too.
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x63, 'a', 'b', 'c', 0x00 }, .{}, .{ .max_string_len = 2 }));
}

test "JSON limits: depth, items and string length" {
    const Text = struct { s: []const u8 };
    // Depth: the object and two arrays.
    const three = "{\"x\":[[0]]}";
    _ = try zerde.json.parseSliceWith(Probe, allocator, three, .{}, .{ .max_depth = 3 });
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(Probe, allocator, three, .{}, .{ .max_depth = 2 }));
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith([]const []const u16, allocator, "[[]]", .{}, .{ .max_depth = 1 }));

    // Items: the object, two keys and two values are five.
    const pairs = "{\"x\":0,\"y\":0}";
    _ = try zerde.json.parseSliceWith(Probe, allocator, pairs, .{}, .{ .max_items = 5 });
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, pairs, .{}, .{ .max_items = 4 }));
    // A skipped number, string and literal each count.
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, "{\"x\":[1,\"a\",null,true,false]}", .{}, .{ .max_items = 6 }));
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith([]const u16, allocator, "[1,2,3]", .{}, .{ .max_items = 3 }));
    const three_items = try zerde.json.parseSliceWith([]const u16, allocator, "[1,2,3]", .{}, .{ .max_items = 4 });
    allocator.free(three_items);

    // String length counts decoded bytes: "\u00e9" is two bytes, and an escape is one.
    const fits = try zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"h\\u00e9\"}", .{}, .{ .max_string_len = 3 });
    allocator.free(fits.s);
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"h\\u00e9\"}", .{}, .{ .max_string_len = 2 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"abc\"}", .{}, .{ .max_string_len = 2 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Probe, allocator, "{\"x\":\"abc\"}", .{}, .{ .max_string_len = 2 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Probe, allocator, "{\"abc\":1}", .{}, .{ .max_string_len = 2 }));
}

test "strict checks the order of the keys of a union, and the items limit counts keys exactly" {
    try expectStrict(Op, error.NonDeterministicEncoding, &.{ 0xa2, 0x02, 0x07, 0x01, 0x00 });
    try expectStrict(Shape, error.NonDeterministicEncoding, &.{ 0xa2, 0x66, 'c', 'i', 'r', 'c', 'l', 'e', 0x01, 0x65, 'l', 'a', 'b', 'e', 'l', 0x61, 'x' });
    // Not strict, the second entry is a length mismatch whatever its order.
    try expectCborError(Op, error.LengthMismatch, &.{ 0xa2, 0x02, 0x07, 0x01, 0x00 });
    // A double that is infinity or NaN is not preferred; a half is.
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x7f, 0xf0, 0, 0, 0, 0, 0, 0 });
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x7f, 0xf8, 0, 0, 0, 0, 0, 0 });
    // An array key is one item and its elements: a map, [1], 0 is four items, however it is reached.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0x01, 0x00 }, .{}, .{ .max_items = 4 });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0x01, 0x00 }, .{}, .{ .max_items = 3 }));
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81, 0x01, 0x00 }, .{}, .{ .max_items = 6 });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81, 0x01, 0x00 }, .{}, .{ .max_items = 5 }));
    // Every JSON value kind counts once: an object, a key, an array and one element is four.
    inline for (.{ "1", "\"a\"", "null", "true", "false", "[]", "{}" }) |element| {
        const text = "{\"x\":[" ++ element ++ "]}";
        _ = try zerde.json.parseSliceWith(Probe, allocator, text, .{}, .{ .max_items = 4 });
        try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, text, .{}, .{ .max_items = 3 }));
    }
}

test "strict checks the order of text keys in a union that also has integer keys" {
    const Wide = union(enum) {
        a: u8,
        c: u8,
        n: u8,
        pub const serde = .{ .fields = .{ .n = .{ .key = 5 } } };
    };
    try expectStrict(Wide, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'c', 0x01, 0x61, 'a', 0x01 });
    try expectStrict(Wide, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'a', 0x01, 0x05, 0x01 });
    _ = try zerde.cbor.parseSliceWith(Wide, allocator, &.{ 0xa1, 0x61, 'c', 0x01 }, .{}, strict);
}

// ---- Raw ---------------------------------------------------------------------------------------------

fn FramedOf(comptime R: type) type {
    return struct { id: u8, meta: R, after: ?u8 = null };
}
const Framed = FramedOf(zerde.cbor.Raw);
const FramedJson = FramedOf(zerde.json.Raw);

test "a CBOR Raw is the item's own bytes, whatever its spelling" {
    // meta is an indefinite map with a non-minimal head and a chunked string: a lenient read keeps it as it is.
    const meta = [_]u8{ 0xbf, 0x61, 'k', 0x9f, 0x18, 0x01, 0x02, 0xff, 0x61, 'j', 0x7f, 0x61, 'a', 0x61, 'b', 0xff, 0xff };
    const input = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ meta ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09 };
    const decoded = try zerde.cbor.parseSlice(Framed, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(u8, 7), decoded.id);
    try std.testing.expectEqualSlices(u8, &meta, decoded.meta.bytes);
    try std.testing.expectEqual(@as(?u8, 9), decoded.after);
    // A default write puts it back unchanged inside the map around it.
    try expectCborBytes(&([_]u8{ 0xbf, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ meta ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09, 0xff }), decoded, .{}, .{});
    // A deterministic write promises deterministic bytes, so it refuses what is not, and takes it
    // once canonicalized: the map sorted, definite, the chunks joined, the head shortened.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, decoded, .{}, .{ .deterministic = true }));
    const canonical = try zerde.cbor.canonicalize(allocator, decoded.meta.bytes);
    defer allocator.free(canonical);
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x61, 'j', 0x62, 'a', 'b', 0x61, 'k', 0x82, 0x01, 0x02 }, canonical);
    const fixed = Framed{ .id = 7, .meta = .{ .bytes = canonical }, .after = 9 };
    try expectCborBytes(&([_]u8{ 0xa3, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ [_]u8{ 0xa2, 0x61, 'j', 0x62, 'a', 'b', 0x61, 'k', 0x82, 0x01, 0x02 } ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09 }), fixed, .{}, .{ .deterministic = true });
    // Any item can be raw: a scalar, an array, a tagged value.
    inline for (.{ &[_]u8{ 0x82, 0x01, 0x02 }, &[_]u8{ 0xc1, 0x1a, 0x00, 0x00, 0x00, 0x01 }, &[_]u8{0xf5} }) |item| {
        const bytes = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a' } ++ item.*;
        const one = try zerde.cbor.parseSlice(Framed, allocator, &bytes);
        defer zerde.free(allocator, one);
        try std.testing.expectEqualSlices(u8, item, one.meta.bytes);
    }
}

test "a CBOR Raw is validated like any item, in the read's mode and limits" {
    const head = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a' };
    const cases = [_]struct { item: []const u8, err: anyerror }{
        .{ .item = &.{ 0x82, 0x01 }, .err = error.UnexpectedEndOfInput }, // truncated
        .{ .item = &.{ 0x62, 0xc3, 0x28 }, .err = error.InvalidUtf8 },
        .{ .item = &.{ 0xa2, 0x01, 0x00, 0x01, 0x00 }, .err = error.DuplicateField },
        .{ .item = &.{0xff}, .err = error.InvalidAdditionalInfo },
        .{ .item = &.{ 0xf8, 0x10 }, .err = error.InvalidSimpleValue },
    };
    for (cases) |case| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &head);
        try input.appendSlice(allocator, case.item);
        try expectCborError(Framed, case.err, input.items);
    }
    // Strict refuses a Raw that is not deterministic; lenient takes it.
    const loose = head ++ [_]u8{ 0x9f, 0x01, 0xff };
    const kept = try zerde.cbor.parseSliceWith(Framed, allocator, &loose, .{}, .{});
    zerde.free(allocator, kept);
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Framed, allocator, &loose, .{}, strict));
    // Limits count inside it: depth, items, string length, and NaN.
    const deep = head ++ [_]u8{ 0x81, 0x81, 0x00 };
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Framed, allocator, &deep, .{}, .{ .max_depth = 2 }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Framed, allocator, &deep, .{}, .{ .max_items = 6 }));
    const nan = head ++ [_]u8{ 0xf9, 0x7e, 0x00 };
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Framed, allocator, &nan, .{}, .{ .refuse_non_finite = true }));
    const long = head ++ [_]u8{ 0x43, 1, 2, 3 };
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Framed, allocator, &long, .{}, .{ .max_string_len = 2 }));
}

test "Raw borrows the input when the parse aliases it, and owns a copy otherwise" {
    const input = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a', 0x82, 0x01, 0x02 };
    const aliased = try zerde.cbor.parseSliceAliased(Framed, allocator, &input);
    const begin = @intFromPtr(&input);
    try std.testing.expect(@intFromPtr(aliased.meta.bytes.ptr) >= begin and @intFromPtr(aliased.meta.bytes.ptr) < begin + input.len);
    const owned = try zerde.cbor.parseSlice(Framed, allocator, &input);
    defer zerde.free(allocator, owned);
    try std.testing.expect(@intFromPtr(owned.meta.bytes.ptr) < begin or @intFromPtr(owned.meta.bytes.ptr) >= begin + input.len);
}

test "Raw in an array, an optional and a union" {
    const Holder = struct { items: []const zerde.cbor.Raw, maybe: ?zerde.cbor.Raw };
    const input = [_]u8{ 0xa2, 0x65, 'i', 't', 'e', 'm', 's', 0x82, 0x01, 0x61, 'x', 0x65, 'm', 'a', 'y', 'b', 'e', 0xf6 };
    const decoded = try zerde.cbor.parseSlice(Holder, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.items.len);
    try std.testing.expectEqualSlices(u8, &.{0x01}, decoded.items[0].bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 'x' }, decoded.items[1].bytes);
    try std.testing.expectEqual(@as(?zerde.cbor.Raw, null), decoded.maybe);
}

test "a JSON Raw is the value's own text without the whitespace around it" {
    const input = "{ \"id\" : 7 , \"meta\" :  { \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" }  , \"after\":9}";
    const decoded = try zerde.json.parseSlice(FramedJson, allocator, input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{ \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" }", decoded.meta.bytes);
    try expectJsonText("{\"id\":7,\"meta\":{ \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" },\"after\":9}", decoded, .{}, .{});
    // It is still checked: syntax, UTF-8, depth, items.
    try expectJsonError(FramedJson, error.UnexpectedToken, "{\"id\":1,\"meta\":{\"a\":}}");
    try expectJsonError(FramedJson, error.InvalidUtf8, "{\"id\":1,\"meta\":\"\xff\"}");
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(FramedJson, allocator, "{\"id\":1,\"meta\":[[1]]}", .{}, .{ .max_depth = 2 }));
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(FramedJson, allocator, "{\"id\":1,\"meta\":[1,2,3]}", .{}, .{ .max_items = 5 }));
}

// ---- bounds and check ----------------------------------------------------------------------------------

fn BoundedOf(comptime R: type) type {
    return struct {
        name: []const u8,
        blob: zerde.ByteString,
        items: []const u16,
        level: u8,
        note: ?[]const u8 = null,
        low: i64 = 0,
        meta: R,

        pub const serde = .{ .fields = .{
            .name = .{ .min_len = 1, .max_len = 4 },
            .blob = .{ .max_len = 3 },
            .items = .{ .min_len = 1, .max_len = 3 },
            .level = .{ .min = 10, .max = 20 },
            .note = .{ .max_len = 2 },
            .low = .{ .min = -5 },
            .meta = .{ .max_len = 4 },
        } };
    };
}
const Bounded = BoundedOf(zerde.cbor.Raw);
const BoundedJson = BoundedOf(zerde.json.Raw);

fn boundedJson(name: []const u8, blob: []const u8, items: []const u8, level: []const u8, extra: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\",\"blob\":\"{s}\",\"items\":{s},\"level\":{s},\"meta\":1{s}}}", .{ name, blob, items, level, extra });
}

test "bounds are enforced on text, bytes, arrays, optionals, raw items and integers" {
    const ok = try boundedJson("abcd", "abc", "[1,2,3]", "20", ",\"note\":\"ab\",\"low\":-5");
    defer allocator.free(ok);
    const parsed = try zerde.json.parseSlice(BoundedJson, allocator, ok);
    zerde.free(allocator, parsed);

    const cases = [_]struct { name: []const u8, blob: []const u8, items: []const u8, level: []const u8, extra: []const u8, err: anyerror }{
        .{ .name = "", .blob = "a", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "abcde", .blob = "a", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "abcd", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1,2,3,4]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "9", .extra = "", .err = error.ValueOutOfRange },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "21", .extra = "", .err = error.ValueOutOfRange },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "10", .extra = ",\"note\":\"abc\"", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "10", .extra = ",\"low\":-6", .err = error.ValueOutOfRange },
    };
    for (cases) |case| {
        const text = try boundedJson(case.name, case.blob, case.items, case.level, case.extra);
        defer allocator.free(text);
        try expectJsonError(BoundedJson, case.err, text);
    }
    // A null optional has no length to bound; a raw item's own length is bounded.
    const with_null = try boundedJson("a", "a", "[1]", "10", ",\"note\":null");
    defer allocator.free(with_null);
    zerde.free(allocator, try zerde.json.parseSlice(BoundedJson, allocator, with_null));
    try expectJsonError(BoundedJson, error.LengthOutOfBounds, "{\"name\":\"a\",\"blob\":\"a\",\"items\":[1],\"level\":10,\"meta\":12345}");
}

test "bounds in CBOR, and a length is refused before anything is allocated" {
    const a = [_]u8{ 0xa5, 0x64, 'n', 'a', 'm', 'e', 0x61, 'x', 0x64, 'b', 'l', 'o', 'b', 0x41, 0x01, 0x65, 'i', 't', 'e', 'm', 's', 0x81, 0x01, 0x65, 'l', 'e', 'v', 'e', 'l', 0x0a, 0x64, 'm', 'e', 't', 'a', 0x01 };
    zerde.free(allocator, try zerde.cbor.parseSlice(Bounded, allocator, &a));

    // An array that claims 1,000 items, with the bytes to hold them, against a bound of 3.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x99, 0x03, 0xe8 });
    try big.appendNTimes(allocator, 0x01, 1000);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), big.items));
    // Text and bytes too long are refused by the same check.
    const long_text = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x65, 'a', 'b', 'c', 'd', 'e' };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), &long_text));
    const long_bytes = [_]u8{ 0xa1, 0x64, 'b', 'l', 'o', 'b', 0x44, 1, 2, 3, 4 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), &long_bytes));
    // An indefinite array is counted as it is read.
    const indefinite = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x9f, 0x01, 0x02, 0x03, 0x04, 0xff };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, allocator, &indefinite));
}

test "bounds can come from the call site, and are not checked on write" {
    const cfg = .{ .fields = .{ .s = .{ .max_len = 2 }, .n = .{ .max = 5 } } };
    const Plain = struct { s: []const u8, n: u8 };
    try expectJsonText("{\"s\":\"abcdef\",\"n\":200}", Plain{ .s = "abcdef", .n = 200 }, cfg, .{});
    const ok = try zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"ab\",\"n\":5}", cfg, .{});
    zerde.free(allocator, ok);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"abc\",\"n\":5}", cfg, .{}));
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"ab\",\"n\":6}", cfg, .{}));
}

const Range = struct {
    lo: u8,
    label: []const u8,
    hi: u8,

    pub fn check(self: Range) error{Invalid}!void {
        if (self.lo > self.hi) return error.Invalid;
    }
};

test "a struct's check runs after it is read and its error is returned" {
    const ok = try zerde.json.parseSlice(Range, allocator, "{\"lo\":1,\"label\":\"x\",\"hi\":2}");
    zerde.free(allocator, ok);
    try expectJsonError(Range, error.Invalid, "{\"lo\":3,\"label\":\"x\",\"hi\":2}");
    const bad = [_]u8{ 0xa3, 0x62, 'l', 'o', 0x03, 0x65, 'l', 'a', 'b', 'e', 'l', 0x61, 'x', 0x62, 'h', 'i', 0x02 };
    try expectCborError(Range, error.Invalid, &bad);
    // A nested struct is checked too, and the failure leaks nothing (the testing allocator checks).
    const Outer = struct { inner: Range, tag: []const u8 };
    try expectJsonError(Outer, error.Invalid, "{\"tag\":\"t\",\"inner\":{\"lo\":9,\"label\":\"x\",\"hi\":2}}");
}

test "an indefinite array stops growing at its bound, and bin checks too" {
    // 1,000 items in an indefinite array, a bound of 3, and an allocator that fails on its second call:
    // the bound is hit before the list grows again.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x9f });
    try big.appendNTimes(allocator, 0x01, 1000);
    try big.append(allocator, 0xff);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), big.items));

    // The binary format reads fields in order and runs `check` as well.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.bin.serialize(&out.writer, Range{ .lo = 5, .label = "x", .hi = 1 });
    try std.testing.expectError(error.Invalid, zerde.bin.parseSlice(Range, allocator, out.written()));
}

// ---- extras ----------------------------------------------------------------------------------------------

fn WithExtrasOf(comptime R: type) type {
    return struct {
        id: u8,
        name: []const u8,
        rest: R,

        pub const serde = .{ .extras = "rest" };
    };
}
const WithExtras = WithExtrasOf(zerde.cbor.Raw);
const WithExtrasJson = WithExtrasOf(zerde.json.Raw);

fn MaybeExtrasOf(comptime R: type) type {
    return struct {
        id: u8,
        rest: ?R = null,

        pub const serde = .{ .extras = "rest", .deny_unknown_fields = true };
    };
}
const MaybeExtras = MaybeExtrasOf(zerde.cbor.Raw);
const MaybeExtrasJson = MaybeExtrasOf(zerde.json.Raw);

test "CBOR extras collect the unknown members as one map in key order" {
    // id, name, then z, a and bb in that order, which is not key order.
    const input = [_]u8{ 0xa5, 0x62, 'i', 'd', 0x01, 0x61, 'z', 0x81, 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'a', 0xf5, 0x62, 'b', 'b', 0x61, 'x' };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0x61, 'a', 0xf5, 0x61, 'z', 0x81, 0x01, 0x62, 'b', 'b', 0x61, 'x' }, decoded.rest.bytes);
    try std.testing.expectEqual(@as(u8, 1), decoded.id);
    // Written back, the extras are merged among the declared members in key order.
    try expectCborBytes(&.{
        0xa5,
        0x61,
        'a',
        0xf5,
        0x61,
        'z',
        0x81,
        0x01,
        0x62,
        'b',
        'b',
        0x61,
        'x',
        0x62,
        'i',
        'd',
        0x01,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
    }, decoded, .{}, .{ .deterministic = true });
    // And a deterministic read of that output reads it back as the same bytes.
    var out = try writeCbor(decoded, .{}, .{ .deterministic = true });
    defer out.deinit();
    const again = try zerde.cbor.parseSliceWith(WithExtras, allocator, out.written(), .{}, .{ .mode = .strict });
    defer zerde.free(allocator, again);
    try std.testing.expectEqualSlices(u8, decoded.rest.bytes, again.rest.bytes);
}

test "without unknown members the extras are an empty map, or null for an optional" {
    const input = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n' };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{0xa0}, decoded.rest.bytes);
    try expectCborBytes(&input, decoded, .{}, .{ .deterministic = true });
    const maybe = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa1, 0x62, 'i', 'd', 0x01 });
    try std.testing.expectEqual(@as(?zerde.cbor.Raw, null), maybe.rest);
    try expectCborBytes(&.{ 0xa1, 0x62, 'i', 'd', 0x01 }, maybe, .{}, .{ .deterministic = true });
    // The default write puts the extras after the declared members.
    const extra = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa2, 0x61, 'a', 0x05, 0x62, 'i', 'd', 0x01 });
    defer zerde.free(allocator, extra);
    try expectCborBytes(&.{ 0xbf, 0x62, 'i', 'd', 0x01, 0x61, 'a', 0x05, 0xff }, extra, .{}, .{});
}

test "extras never hold a declared key, and an extras entry that repeats one is refused on write" {
    // The extras field's own name is an ordinary unknown key.
    const named = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'r', 'e', 's', 't', 0x07 });
    defer zerde.free(allocator, named);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x64, 'r', 'e', 's', 't', 0x07 }, named.rest.?.bytes);
    // An entry for `id` built by hand cannot be written, in any order.
    const clash = MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xa1, 0x62, 'i', 'd', 0x02 } } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, clash, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, clash, .{}, .{}));
    // The same key twice in the input is refused on read, extras or not.
    try expectCborError(MaybeExtras, error.DuplicateField, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x61, 'a', 0x00, 0x61, 'a', 0x01 });
}

test "extras are checked as the read's mode and limits say" {
    // A key that is not text cannot be an extras key.
    try expectCborError(WithExtras, error.UnexpectedType, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x05, 0x00 });
    // Strict refuses a non-deterministic value kept in extras; lenient keeps it as it is.
    const loose = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'x', 0x9f, 0x01, 0xff };
    const kept = try zerde.cbor.parseSlice(WithExtras, allocator, &loose);
    defer zerde.free(allocator, kept);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'x', 0x9f, 0x01, 0xff }, kept.rest.bytes);
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, .{ .mode = .strict }));
    // Limits count inside it.
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, .{ .max_depth = 1 }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, .{ .max_items = 7 }));
}

test "a struct with extras inside another keeps its own" {
    const Outer = struct {
        inner: WithExtras,
        tag: u8,
        rest: zerde.cbor.Raw,

        pub const serde = .{ .extras = "rest" };
    };
    // Outer extras "p", then the inner struct with its own extras "q", then "tag", then outer extras "o".
    const input = [_]u8{
        0xa4,
        0x61,
        'p',
        0x01,
        0x65,
        'i',
        'n',
        'n',
        'e',
        'r',
        0xa3,
        0x62,
        'i',
        'd',
        0x01,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
        0x61,
        'q',
        0x02,
        0x63,
        't',
        'a',
        'g',
        0x03,
        0x61,
        'o',
        0x04,
    };
    const decoded = try zerde.cbor.parseSlice(Outer, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'q', 0x02 }, decoded.inner.rest.bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x61, 'o', 0x04, 0x61, 'p', 0x01 }, decoded.rest.bytes);
    try std.testing.expectEqual(@as(u8, 3), decoded.tag);
}

test "JSON extras keep their members in input order, with values as read" {
    const input = "{\"id\":1,\"z\" : [ 1 , 2 ],\"name\":\"n\",\"k\\u00e9\":{ \"x\" : null }}";
    const decoded = try zerde.json.parseSlice(WithExtrasJson, allocator, input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{\"z\":[ 1 , 2 ],\"k\xc3\xa9\":{ \"x\" : null }}", decoded.rest.bytes);
    try expectJsonText("{\"id\":1,\"name\":\"n\",\"z\":[ 1 , 2 ],\"k\xc3\xa9\":{ \"x\" : null }}", decoded, .{}, .{});
    // No unknown members: `{}`, or null; both write nothing.
    const none = try zerde.json.parseSlice(WithExtrasJson, allocator, "{\"id\":1,\"name\":\"n\"}");
    defer zerde.free(allocator, none);
    try std.testing.expectEqualStrings("{}", none.rest.bytes);
    try expectJsonText("{\"id\":1,\"name\":\"n\"}", none, .{}, .{});
    const maybe = try zerde.json.parseSlice(MaybeExtrasJson, allocator, "{\"id\":1}");
    try expectJsonText("{\"id\":1}", maybe, .{}, .{});
}

test "a JSON extras member that repeats a declared one is refused, however it is escaped" {
    for ([_][]const u8{ "{\"id\":2}", "{\"\\u0069d\":2}", "{\"x\":1,\"i\\u0064\":2}", "{\"\\u0069\\u0064\":2}" }) |rest| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const clash = MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = rest } };
        try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, clash, .{}, .{}));
    }
    // Close but not equal is fine.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = "{\"idx\":2,\"i\":3,\"\\u00e9\":4}" } }, .{}, .{});
    try std.testing.expectEqualStrings("{\"id\":1,\"idx\":2,\"i\":3,\"\\u00e9\":4}", out.written());
    // A repeated key in the input is still refused as a duplicate.
    try expectJsonError(MaybeExtrasJson, error.DuplicateField, "{\"id\":1,\"id\":2}");
}

test "JSON extras are checked while they are read" {
    try expectJsonError(WithExtrasJson, error.UnexpectedToken, "{\"id\":1,\"name\":\"n\",\"x\":{\"a\":}}");
    try expectJsonError(WithExtrasJson, error.InvalidUtf8, "{\"id\":1,\"name\":\"n\",\"x\":\"\xff\"}");
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(WithExtrasJson, allocator, "{\"id\":1,\"name\":\"n\",\"x\":[[1]]}", .{}, .{ .max_depth = 2 }));
}

test "extras keys are written escaped, and a malformed extras item is an error" {
    const decoded = try zerde.json.parseSlice(MaybeExtrasJson, allocator, "{\"id\":1,\"a\\\"b\":1,\"c\\nd\":2}");
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{\"a\\\"b\":1,\"c\\nd\":2}", decoded.rest.?.bytes);
    try expectJsonText("{\"id\":1,\"a\\\"b\":1,\"c\\nd\":2}", decoded, .{}, .{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A Raw that is not a map cannot be extras.
    try std.testing.expectError(error.UnexpectedType, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{0x01} } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xbf, 0xff } } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xa1, 0x61 } } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedToken, zerde.serializeWith(zerde.json, &out.writer, MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = "[1]" } }, .{}, .{}));
}

test "extras that sort after a declared member are written after it" {
    // "zz" sorts after "id" and before "name"; "name2" after "name".
    const input = [_]u8{ 0xa4, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x62, 'z', 'z', 0x02, 0x65, 'n', 'a', 'm', 'e', '2', 0x03 };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try expectCborBytes(&.{
        0xa4,
        0x62,
        'i',
        'd',
        0x01,
        0x62,
        'z',
        'z',
        0x02,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
        0x65,
        'n',
        'a',
        'm',
        'e',
        '2',
        0x03,
    }, decoded, .{}, .{ .deterministic = true });
}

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
    var deep = try zerde.cbor.pullReader(allocator, &.{ 0x81, 0x81, 0x00 }, .{ .max_depth = 1 });
    defer deep.deinit();
    _ = try deep.next();
    try std.testing.expectError(error.CborNestingTooDeep, deep.next());
    var many = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x01, 0x02 }, .{ .max_items = 2 });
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
    var deep = try zerde.json.pullReader(allocator, "[[1]]", .{ .max_depth = 1 });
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
    var reader = try zerde.cbor.pullReader(allocator, &.{ 0xa1, 0x01, 0x00 }, .{ .max_items = 3 });
    defer reader.deinit();
    while (try reader.next()) |_| {}
    var tight = try zerde.cbor.pullReader(allocator, &.{ 0xa1, 0x01, 0x00 }, .{ .max_items = 2 });
    defer tight.deinit();
    _ = try tight.next();
    _ = try tight.next();
    try std.testing.expectError(error.TooManyItems, tight.next());
    var json = try zerde.json.pullReader(allocator, "{\"a\":[1]}", .{ .max_items = 4 });
    defer json.deinit();
    while (try json.next()) |_| {}
    var json_tight = try zerde.json.pullReader(allocator, "{\"a\":[1]}", .{ .max_items = 3 });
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

fn valueBytes(comptime Format: type, comptime cfg: anytype, build: *const fn (w: *Format.ValueWriter) anyerror!void) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var w = Format.valueWriter(allocator, &out.writer, cfg);
    defer w.deinit();
    try build(&w);
    try w.finish();
    return out.toOwnedSlice();
}

fn buildMixed(comptime Format: type) *const fn (w: *Format.ValueWriter) anyerror!void {
    return struct {
        fn run(w: *Format.ValueWriter) anyerror!void {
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

test "a JSON value writer sorts keys like deterministic CBOR, and writes arrays as they come" {
    const sorted = try valueBytes(zerde.json, .{}, buildMixed(zerde.json));
    defer allocator.free(sorted);
    try std.testing.expectEqualStrings("{\"a\":null,\"b\":[1,2.5,\"x\"],\"cc\":{\"y\":false,\"z\":true}}", sorted);
    const kept = try valueBytes(zerde.json, .{ .sort_keys = false }, buildMixed(zerde.json));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("{\"b\":[1,2.5,\"x\"],\"a\":null,\"cc\":{\"z\":true,\"y\":false}}", kept);
    // Keys escape, an array of maps nests, bytes follow the config.
    const Build = struct {
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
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
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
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
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
            try w.beginMap();
            try w.writeInt(1);
        }
    };
    try std.testing.expectError(error.UnexpectedType, valueBytes(zerde.json, .{}, NumberKey.run));
    const Nan = struct {
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
            try w.writeFloat(std.math.nan(f64));
        }
    };
    try std.testing.expectError(error.NonFiniteFloat, valueBytes(zerde.json, .{}, Nan.run));
    const Bad = struct {
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
            try w.writeBytes("\xff");
        }
    };
    try std.testing.expectError(error.InvalidUtf8, valueBytes(zerde.json, .{}, Bad.run));
    const Unclosed = struct {
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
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
    var json_writer = zerde.json.valueWriter(allocator, &json_out.writer, .{});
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
        fn run(w: *zerde.json.ValueWriter) anyerror!void {
            try w.beginMap();
            try w.writeText("aa");
            try w.writeInt(1);
            try w.writeText("b");
            try w.writeInt(2);
            try w.endMap();
        }
    };
    const bytes = try valueBytes(zerde.json, .{}, Build.run);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"b\":2,\"aa\":1}", bytes);
}

// ---- wire types with hooks --------------------------------------------------------------------------------------

/// An optional that is an empty or one-element array on the wire: `[]` or `[v]`.
fn Opt(comptime T: type) type {
    return struct {
        value: ?T = null,

        const Self = @This();

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!Self {
            _ = gpa;
            const begin = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            if (begin != .array_begin) return error.UnexpectedType;
            const first = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            switch (first) {
                .array_end => return .{ .value = null },
                .integer => |n| {
                    const end = (try reader.next()) orelse return error.UnexpectedEndOfInput;
                    if (end != .array_end) return error.LengthMismatch;
                    return .{ .value = std.math.cast(T, n) orelse return error.IntegerOverflow };
                },
                else => return error.UnexpectedType,
            }
        }

        pub fn zerdeEncode(self: Self, encoder: anytype) anyerror!void {
            try encoder.beginArray(if (self.value == null) 0 else 1);
            if (self.value) |v| try encoder.writeInt(v);
            try encoder.endArray();
        }
    };
}

/// A fixed-size id carried as one integer.
const Id = struct {
    n: u32,

    pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!Id {
        _ = gpa;
        const event = (try reader.next()) orelse return error.UnexpectedEndOfInput;
        return switch (event) {
            .integer => |n| .{ .n = std.math.cast(u32, n) orelse return error.IntegerOverflow },
            else => error.UnexpectedType,
        };
    }

    pub fn zerdeEncode(self: Id, encoder: anytype) anyerror!void {
        try encoder.writeInt(self.n);
    }
};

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
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Doc, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x65, 'm', 'a', 'y', 'b', 'e', 0x80, 0x64, 'c', 'm', 'd', 's', 0x80 }, .{}, .{ .max_depth = 1 }));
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

// ---- reflection ---------------------------------------------------------------------------------------------

fn check(comptime ok: bool, comptime line: u32) void {
    if (!ok) @compileError(std.fmt.comptimePrint("reflection expectation failed at line {d}", .{line}));
}

const Described = struct {
    key: zerde.ByteString,
    commit_time: [8]u8,
    record_type: []const u8,
    level: u8,
    state: Level,
    tags: []const u16,
    nick: ?[]const u8 = null,
    patch: ??u8 = null,
    meta: zerde.cbor.Raw,
    wired: Id,
    rest: ?zerde.cbor.Raw = null,

    pub const serde = .{
        .extras = "rest",
        .rename_all = .camelCase,
        .fields = .{
            .key = .{ .key = 0, .max_len = 1024 },
            .commit_time = .{ .key = 1 },
            .record_type = .{ .key = 2, .min_len = 1, .max_len = 63 },
            .level = .{ .key = 3, .min = 1, .max = 9 },
            .state = .{ .key = 4 },
            .tags = .{ .rename = "labels", .max_len = 8 },
            .nick = .{ .optional = .absent },
        },
    };
};

test "reflect lists the fields of a struct as the typed layer sees them" {
    const info = comptime zerde.reflect.fields(Described, .{});
    comptime {
        check(info.len == 11, @src().line);
        check(std.mem.eql(u8, info[0].name, "key") and info[0].wire.integer == 0 and info[0].kind == .byte_string, @src().line);
        check(info[0].bounds.max_len == 1024 and info[0].bounds.min_len == 0, @src().line);
        check(info[1].kind == .byte_array and info[1].wire.integer == 1, @src().line);
        check(info[2].kind == .text and info[2].bounds.min_len == 1 and info[2].bounds.max_len == 63, @src().line);
        check(info[3].kind == .int and info[3].type == u8 and info[3].bounds.min.? == 1 and info[3].bounds.max.? == 9, @src().line);
        check(info[4].kind == .@"enum" and info[4].type == Level, @src().line);
        // A rename wins over rename_all; a field with neither is camelCased.
        check(info[5].kind == .list and std.mem.eql(u8, info[5].wire.text, "labels"), @src().line);
        check(info[6].kind == .optional and info[6].optional == .absent and info[6].has_default and !info[6].nested_optional, @src().line);
        check(info[7].nested_optional and info[7].kind == .optional, @src().line);
        check(info[8].kind == .raw and !info[8].has_default and !info[8].extras, @src().line);
        check(info[9].kind == .hook, @src().line);
        check(info[10].extras and info[10].kind == .optional, @src().line);
        check(!info[5].has_default and info[5].optional == .lenient, @src().line);
    }
    // A field whose default is null has a default (the outer optional is set), and its value is null.
    try std.testing.expect(zerde.reflect.defaultOf(Described, "patch") != null);
    try std.testing.expect(zerde.reflect.defaultOf(Described, "patch").? == null);
    try std.testing.expect(zerde.reflect.defaultOf(Described, "level") == null);
    try std.testing.expectEqual(@as(u8, 1), comptime zerde.reflect.intRange(u8).min + 1);
    try std.testing.expectEqual(@as(i128, 255), comptime zerde.reflect.intRange(u8).max);
    try std.testing.expectEqual(@as(i128, std.math.maxInt(u64)), comptime zerde.reflect.intRange(u64).max);
    try std.testing.expect(zerde.reflect.childOf([]const u16) == u16);
}

test "reflect follows the call site's overrides and renames" {
    const Plain = struct { first_name: []const u8, age: u8 };
    const info = comptime zerde.reflect.fields(Plain, .{ .rename_all = .camelCase, .fields = .{ .age = .{ .key = 7, .max = 120 } } });
    comptime {
        check(std.mem.eql(u8, info[0].wire.text, "firstName"), @src().line);
        check(info[1].wire.integer == 7 and info[1].bounds.max.? == 120, @src().line);
    }
}

test "reflect gives the order a write emits, extras left out" {
    const declaration = comptime zerde.reflect.writeOrder(Described, zerde.cbor, .{}, .{});
    const deterministic = comptime zerde.reflect.writeOrder(Described, zerde.cbor, .{}, .{ .deterministic = true });
    comptime {
        check(declaration.len == 10 and declaration[0] == 0 and declaration[9] == 9, @src().line);
        // Integer keys ascending (0, 1, 2, 3, 4), then the text keys by length, then bytewise.
        check(deterministic.len == 10, @src().line);
        for (0..5) |index| check(deterministic[index] == index, @src().line);
        // Then by length: "meta" (8) and "nick" (6), "patch" (7) and "wired" (9), "labels" (5).
        check(deterministic[5] == 8 and deterministic[6] == 6 and deterministic[7] == 7 and deterministic[8] == 9 and deterministic[9] == 5, @src().line);
    }
}

test "reflect describes unions and enums" {
    const ops = comptime zerde.reflect.variants(Op, .{});
    comptime {
        check(ops.len == 3, @src().line);
        check(ops[0].kind == .none and ops[0].wire.integer == 1 and std.mem.eql(u8, ops[0].name, "ping"), @src().line);
        check(ops[1].kind == .int and ops[1].wire.integer == 2, @src().line);
        check(ops[2].kind == .@"struct" and ops[2].wire.integer == 24, @src().line);
    }
    const names = comptime zerde.reflect.variants(Shape, .{});
    comptime check(names[1].wire == .text and std.mem.eql(u8, names[1].wire.text, "circle"), @src().line);
    const level = comptime zerde.reflect.enumInfo(Level, .{});
    comptime {
        check(level.repr == .integer and level.values.len == 2, @src().line);
        check(level.values[1].value == 9 and std.mem.eql(u8, level.values[1].name, "high"), @src().line);
    }
    comptime check(zerde.reflect.enumInfo(enum { a, b }, .{}).repr == .name, @src().line);
}

/// A generator over the reflection: a TypeScript-like declaration of a struct, built at comptime.
fn describeStruct(comptime T: type) []const u8 {
    comptime {
        var text: []const u8 = "{ ";
        for (zerde.reflect.fields(T, .{})) |field| {
            if (field.extras) continue;
            const name = switch (field.wire) {
                .text => |t| t,
                .integer => |n| std.fmt.comptimePrint("{d}", .{n}),
            };
            const ts = switch (field.kind) {
                .int, .float => "number",
                .text => "string",
                .byte_string, .byte_array => "bytes",
                .list => "array",
                .optional => "maybe",
                else => "other",
            };
            text = text ++ name ++ ": " ++ ts ++ "; ";
        }
        return text ++ "}";
    }
}

test "a generator can be written against the reflection alone" {
    try std.testing.expectEqualStrings("{ 0: bytes; 1: bytes; 2: string; 3: number; 4: other; labels: array; nick: maybe; patch: maybe; meta: other; wired: other; }", comptime describeStruct(Described));
}

test "a JSON encode hook refuses NaN and nests no deeper than 128" {
    const Nan = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.writeFloat(std.math.nan(f64));
        }
    };
    const Deep = struct {
        depth: usize,

        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            for (0..self.depth) |_| try encoder.beginArray(1);
            try encoder.writeNull();
            for (0..self.depth) |_| try encoder.endArray();
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonFiniteFloat, zerde.serializeWith(zerde.json, &out.writer, Nan{}, .{}, .{}));
    try zerde.serializeWith(zerde.json, &out.writer, Deep{ .depth = 128 }, .{}, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, Deep{ .depth = 129 }, .{}, .{}));
}

// ---- review fixes: leaks on failure, chunk bounds -----------------------------------------------------------------

fn parseListOfText(gpa: std.mem.Allocator, input: []const u8) !void {
    const parsed = try zerde.json.parseSlice(struct { b: []const []const u8, n: u8 }, gpa, input);
    zerde.free(gpa, parsed);
}

fn parseCborListOfText(gpa: std.mem.Allocator, input: []const u8) !void {
    const parsed = try zerde.cbor.parseSlice(struct { b: []const []const u8, n: u8 }, gpa, input);
    zerde.free(gpa, parsed);
}

test "a slice of strings leaks nothing when an allocation fails in the middle" {
    try std.testing.checkAllAllocationFailures(moving_allocator, parseListOfText, .{"{\"b\":[\"p\",\"q\",\"r\"],\"n\":1}"});
    try std.testing.checkAllAllocationFailures(moving_allocator, parseCborListOfText, .{&[_]u8{ 0xa2, 0x61, 'b', 0x9f, 0x61, 'p', 0x61, 'q', 0xff, 0x61, 'n', 0x01 }});
}

test "a decode hook that stops short frees what it built" {
    const Early = struct {
        text: []const u8,

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = (try reader.next()) orelse return error.UnexpectedEndOfInput; // [
            const first = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            return .{ .text = try gpa.dupe(u8, first.text) };
        }

        pub fn zerdeFree(self: @This(), gpa: std.mem.Allocator) void {
            gpa.free(self.text);
        }
    };
    try expectJsonError(struct { e: Early }, error.HookIncomplete, "{\"e\":[\"ab\",\"c\"]}");
}

test "a chunked string is refused at its bound before it is joined" {
    const Capped = struct {
        s: []const u8,
        pub const serde = .{ .fields = .{ .s = .{ .max_len = 2 } } };
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x7f });
    for (0..64) |_| try input.appendSlice(allocator, &.{ 0x64, 'a', 'b', 'c', 'd' });
    try input.append(allocator, 0xff);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Capped, failing.allocator(), input.items));
    try std.testing.expect(failing.allocated_bytes <= 16);
    // Bytes too.
    const CappedBytes = struct {
        b: zerde.ByteString,
        pub const serde = .{ .fields = .{ .b = .{ .max_len = 2 } } };
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, &.{ 0xa1, 0x61, 'b', 0x5f });
    for (0..64) |_| try bytes.appendSlice(allocator, &.{ 0x44, 1, 2, 3, 4 });
    try bytes.append(allocator, 0xff);
    var failing_bytes = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(CappedBytes, failing_bytes.allocator(), bytes.items));
    try std.testing.expect(failing_bytes.allocated_bytes <= 16);
    // Within the bound a chunked string is read, and max_string_len still applies.
    const ok = try zerde.cbor.parseSlice(Capped, allocator, &.{ 0xa1, 0x61, 's', 0x7f, 0x61, 'a', 0x61, 'b', 0xff });
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualStrings("ab", ok.s);
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Capped, allocator, &.{ 0xa1, 0x61, 's', 0x7f, 0x62, 'a', 'b', 0xff }, .{}, .{ .max_string_len = 1 }));
}

test "a writer refuses text that is not UTF-8 in either format, so its output reads back" {
    const Text = struct { s: []const u8 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "ok\xc3" }, .{}, .{}));
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    // A key is text too.
    const Keyed2 = struct {
        f: u8,
        pub const serde = .{ .fields = .{ .f = .{ .rename = "k" } } };
    };
    try zerde.serializeWith(zerde.json, &out.writer, Keyed2{ .f = 1 }, .{}, .{});
    // The value writers and encode hooks too.
    var cbor = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer cbor.deinit();
    try std.testing.expectError(error.InvalidUtf8, cbor.writeText("\xed\xa0\x80"));
    var json = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer json.deinit();
    try std.testing.expectError(error.InvalidUtf8, json.writeText("\xc0\xaf"));
    // Valid multi-byte text passes.
    try zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "h\xc3\xa9 \xe2\x82\xac" }, .{}, .{});
    try zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "h\xc3\xa9 \xe2\x82\xac" }, .{}, .{});
}

// ---- every entry point applies the whole read configuration ------------------------------------------------------

const OneA = struct { a: u8 };

test "every CBOR entry point applies mode, limits and refuse_non_finite" {
    // An indefinite map: lenient reads it, strict_mode refuses it.
    const loose = [_]u8{ 0xbf, 0x61, 'a', 0x01, 0xff };
    const strict_mode = .{ .mode = .strict };
    const E = error.NonDeterministicEncoding;
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.cbor.parseSliceAliasedWith(OneA, allocator, &loose, .{}, strict_mode));
    var reader: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.cbor.deserializeWith(OneA, allocator, &reader, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceAliasedWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceOwnedWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    var again: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.deserializeWith(zerde.cbor, OneA, allocator, &again, .{}, strict_mode));
    var third: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.deserializeOwnedWith(zerde.cbor, OneA, allocator, &third, .{}, strict_mode));
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(E, zerde.parseSliceWithDiagnostics(zerde.cbor, OneA, allocator, &loose, &diagnostic, .{}, strict_mode));
    try std.testing.expectError(E, zerde.value.parseSliceWith(zerde.cbor, allocator, &loose, strict_mode));
    var fourth: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.value.deserializeWith(zerde.cbor, allocator, &fourth, strict_mode));
    var pull = try zerde.cbor.pullReader(allocator, &loose, strict_mode);
    defer pull.deinit();
    try std.testing.expectError(E, pull.next());
    // Lenient still reads it, aliased or not.
    try std.testing.expectEqual(@as(u8, 1), (try zerde.cbor.parseSliceAliasedWith(OneA, allocator, &loose, .{}, .{})).a);

    // A limit and a refused NaN apply to the aliased read as to the owned one.
    const nan = [_]u8{ 0xa1, 0x61, 'a', 0xf9, 0x7e, 0x00 };
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceAliasedWith(struct { a: f64 }, allocator, &nan, .{}, .{ .refuse_non_finite = true }));
    const text = [_]u8{ 0xa1, 0x61, 'a', 0x63, 'x', 'y', 'z' };
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceAliasedWith(struct { a: []const u8 }, allocator, &text, .{}, .{ .max_string_len = 2 }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceAliasedWith(OneA, allocator, &.{ 0xa1, 0x61, 'a', 0x01 }, .{}, .{ .max_items = 1 }));
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceAliasedWith(struct { a: zerde.cbor.Raw }, allocator, &.{ 0xa1, 0x61, 'a', 0x81, 0x01 }, .{}, .{ .max_depth = 1 }));
}

test "every JSON entry point applies the limits" {
    const input = "{\"a\":1}";
    const limits = .{ .max_items = 1 };
    const E = error.TooManyItems;
    try std.testing.expectError(E, zerde.json.parseSliceWith(OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.json.parseSliceAliasedWith(OneA, allocator, input, .{}, limits));
    var reader: std.Io.Reader = .fixed(input);
    try std.testing.expectError(E, zerde.json.deserializeWith(OneA, allocator, &reader, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceAliasedWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceOwnedWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.value.parseSliceWith(zerde.json, allocator, input, limits));
    var pull = try zerde.json.pullReader(allocator, input, limits);
    defer pull.deinit();
    var failed = false;
    while (pull.next() catch |err| blk: {
        try std.testing.expectEqual(E, err);
        failed = true;
        break :blk null;
    }) |_| {}
    try std.testing.expect(failed);
    // Depth and string length reach the aliased read too.
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceAliasedWith(struct { a: zerde.json.Raw }, allocator, "{\"a\":[1]}", .{}, .{ .max_depth = 1 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceAliasedWith(struct { a: []const u8 }, allocator, "{\"a\":\"xyz\"}", .{}, .{ .max_string_len = 2 }));
    try std.testing.expectEqual(@as(u8, 1), (try zerde.json.parseSliceAliasedWith(OneA, allocator, input, .{}, .{})).a);
}

// ---- a deterministic write is deterministic: Raw, extras and the encode hook -------------------------------------

/// A hook that runs `script(encoder)`, for what a hook can get wrong.
fn Scripted(comptime script: anytype) type {
    return struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try script(encoder);
        }
    };
}

fn expectHookCbor(comptime script: anytype, comptime deterministic: bool, expected: anyerror![]const u8) !void {
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    const result = zerde.serializeWith(zerde.cbor, &sink.writer, Scripted(script){}, .{}, .{ .deterministic = deterministic });
    if (expected) |bytes| {
        try result;
        try std.testing.expectEqualSlices(u8, bytes, sink.written());
    } else |err| try std.testing.expectError(err, result);
}

test "a CBOR encode hook meets the lengths it states" {
    const S = struct {
        fn two(e: anytype) !void {
            try e.beginArray(2);
            try e.writeInt(1);
            try e.endArray();
        }
        fn one(e: anytype) !void {
            try e.beginArray(1);
            try e.writeInt(1);
            try e.writeInt(2);
        }
        fn evenMap(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText("k");
            try e.endMap();
        }
        fn exact(e: anytype) !void {
            try e.beginArray(2);
            try e.writeInt(1);
            try e.writeInt(2);
            try e.endArray();
        }
        fn two_items(e: anytype) !void {
            try e.writeInt(1);
            try e.writeInt(2);
        }
        fn nothing(e: anytype) !void {
            _ = e;
        }
        fn stray_end(e: anytype) !void {
            try e.endArray();
        }
        fn wrong_end(e: anytype) !void {
            try e.beginArray(0);
            try e.endMap();
        }
        fn unfinished(e: anytype) !void {
            try e.beginArray(0);
        }
    };
    inline for ([_]bool{ false, true }) |deterministic| {
        try expectHookCbor(S.two, deterministic, error.LengthMismatch);
        try expectHookCbor(S.one, deterministic, error.LengthMismatch);
        try expectHookCbor(S.evenMap, deterministic, error.LengthMismatch);
        try expectHookCbor(S.exact, deterministic, &.{ 0x82, 0x01, 0x02 });
        try expectHookCbor(S.two_items, deterministic, error.LengthMismatch);
        try expectHookCbor(S.nothing, deterministic, error.LengthMismatch);
        try expectHookCbor(S.stray_end, deterministic, error.UnbalancedContainers);
        try expectHookCbor(S.wrong_end, deterministic, error.UnbalancedContainers);
        try expectHookCbor(S.unfinished, deterministic, error.LengthMismatch);
    }
}

test "a CBOR encode hook is bound to the nesting a reader accepts, to UTF-8 and to well-formed raw items" {
    const S = struct {
        fn nested(comptime depth: usize) fn (anytype) anyerror!void {
            return struct {
                fn run(e: anytype) anyerror!void {
                    for (0..depth) |_| try e.beginArray(1);
                    try e.writeNull();
                    for (0..depth) |_| try e.endArray();
                }
            }.run;
        }
        fn badText(e: anytype) !void {
            try e.writeText("\xff");
        }
        fn badKey(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText("\xc3");
        }
        fn rawJunk(e: anytype) !void {
            try e.writeRaw(&.{ 0xff, 0xff });
        }
        fn rawShort(e: anytype) !void {
            try e.writeRaw(&.{ 0x82, 0x01 });
        }
        fn rawTrailing(e: anytype) !void {
            try e.writeRaw(&.{ 0x01, 0x02 });
        }
        fn rawText(e: anytype) !void {
            try e.writeRaw(&.{ 0x61, 0xff });
        }
        fn rawGood(e: anytype) !void {
            try e.writeRaw(&.{ 0x82, 0x01, 0x02 });
        }
    };
    inline for ([_]bool{ false, true }) |deterministic| {
        try expectHookCbor(S.nested(127), deterministic, &(@as([127]u8, @splat(0x81)) ++ [_]u8{0xf6}));
        try expectHookCbor(S.nested(129), deterministic, error.CborNestingTooDeep);
        try expectHookCbor(S.badText, deterministic, error.InvalidUtf8);
        try expectHookCbor(S.badKey, deterministic, error.InvalidUtf8);
        try expectHookCbor(S.rawJunk, deterministic, error.InvalidAdditionalInfo);
        try expectHookCbor(S.rawShort, deterministic, error.UnexpectedEndOfInput);
        try expectHookCbor(S.rawTrailing, deterministic, error.TrailingCharacters);
        try expectHookCbor(S.rawText, deterministic, error.InvalidUtf8);
        try expectHookCbor(S.rawGood, deterministic, &.{ 0x82, 0x01, 0x02 });
    }
}

test "a deterministic CBOR encode hook writes keys in ascending order, nested maps included" {
    const S = struct {
        fn nested(e: anytype) !void {
            try e.beginMap(2);
            try e.writeText("b");
            try e.beginMap(2);
            try e.writeInt(1);
            try e.writeNull();
            try e.writeInt(2);
            try e.writeNull();
            try e.endMap();
            // The key before this one is "b", not an inner key: "c" follows it.
            try e.writeText("c");
            try e.writeBool(true);
            try e.endMap();
        }
        fn outer_back(e: anytype) !void {
            try e.beginMap(2);
            try e.writeText("b");
            try e.beginMap(1);
            try e.writeText("zz");
            try e.writeNull();
            try e.endMap();
            try e.writeText("a");
            try e.writeNull();
            try e.endMap();
        }
        fn inner_fresh(e: anytype) !void {
            // Each map starts its own order: "a" in the inner map is fine after "b" in the outer.
            try e.beginMap(1);
            try e.writeText("b");
            try e.beginMap(2);
            try e.writeText("a");
            try e.writeNull();
            try e.writeText("c");
            try e.writeNull();
            try e.endMap();
            try e.endMap();
        }
        fn inner_unsorted(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText("b");
            try e.beginMap(2);
            try e.writeText("c");
            try e.writeNull();
            try e.writeText("a");
            try e.writeNull();
        }
        fn mixed(e: anytype) !void {
            // Integers sort before text, by their encoded bytes: 1, 255, "a".
            try e.beginMap(3);
            try e.writeInt(1);
            try e.writeNull();
            try e.writeInt(255);
            try e.writeNull();
            try e.writeText("a");
            try e.writeNull();
            try e.endMap();
        }
        fn mixed_back(e: anytype) !void {
            try e.beginMap(2);
            try e.writeText("a");
            try e.writeNull();
            try e.writeInt(1);
        }
        fn array_key(e: anytype) !void {
            try e.beginMap(1);
            try e.beginArray(0);
        }
        fn raw_key(e: anytype) !void {
            try e.beginMap(2);
            try e.writeRaw(&.{0x01});
            try e.writeNull();
            try e.writeRaw(&.{0x02});
            try e.writeNull();
            try e.endMap();
        }
        fn long_key(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText(&@as([2000]u8, @splat('k')));
        }
        fn long_value(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText("k");
            try e.writeText(&@as([2000]u8, @splat('v')));
            try e.endMap();
        }
    };
    try expectHookCbor(S.nested, true, &.{ 0xa2, 0x61, 'b', 0xa2, 0x01, 0xf6, 0x02, 0xf6, 0x61, 'c', 0xf5 });
    try expectHookCbor(S.outer_back, true, error.NonDeterministicEncoding);
    try expectHookCbor(S.inner_fresh, true, &.{ 0xa1, 0x61, 'b', 0xa2, 0x61, 'a', 0xf6, 0x61, 'c', 0xf6 });
    try expectHookCbor(S.inner_unsorted, true, error.NonDeterministicEncoding);
    try expectHookCbor(S.mixed, true, &.{ 0xa3, 0x01, 0xf6, 0x18, 0xff, 0xf6, 0x61, 'a', 0xf6 });
    try expectHookCbor(S.mixed_back, true, error.NonDeterministicEncoding);
    try expectHookCbor(S.array_key, true, error.UnexpectedType);
    try expectHookCbor(S.raw_key, true, &.{ 0xa2, 0x01, 0xf6, 0x02, 0xf6 });
    try expectHookCbor(S.long_key, true, error.KeyTooLong);
    // The key buffer is for keys only: a long value streams, and a default write has no key limit.
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try zerde.serializeWith(zerde.cbor, &sink.writer, Scripted(S.long_value){}, .{}, .{ .deterministic = true });
    sink.clearRetainingCapacity();
    // (The hook's map is never closed, which `finish` refuses: the length error is the only one.)
    try std.testing.expectError(error.LengthMismatch, zerde.serializeWith(zerde.cbor, &sink.writer, Scripted(S.long_key){}, .{}, .{}));
}

test "a deterministic write of a Raw or of extras is deterministic, or refused" {
    // Lenient reads keep what they were given.
    const lenient_cases = [_][]const u8{
        &.{ 0x18, 0x01 }, // 1 in a longer head
        &.{ 0x9f, 0x01, 0xff }, // indefinite array
        &.{ 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0 }, // 1.0 as a double
        &.{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 }, // keys out of order
        &.{ 0xc1, 0x01 }, // a tag
        &.{ 0x7f, 0x61, 'a', 0xff }, // chunked text
    };
    for (lenient_cases) |meta| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &.{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'm', 'e', 't', 'a' });
        try input.appendSlice(allocator, meta);
        const decoded = try zerde.cbor.parseSlice(Framed, allocator, input.items);
        defer zerde.free(allocator, decoded);
        // The default write puts it back.
        var plain = try writeCbor(decoded, .{}, .{});
        defer plain.deinit();
        try std.testing.expect(std.mem.indexOf(u8, plain.written(), meta) != null);
        // A deterministic write refuses it...
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const refused = zerde.serializeWith(zerde.cbor, &out.writer, decoded, .{}, .{ .deterministic = true });
        try std.testing.expect(std.meta.isError(refused));
        // ...and writes what canonicalize gives, which a strict read accepts as it stands.
        if (zerde.cbor.canonicalize(allocator, meta)) |canonical| {
            defer allocator.free(canonical);
            var det = try writeCbor(Framed{ .id = 1, .meta = .{ .bytes = canonical } }, .{}, .{ .deterministic = true });
            defer det.deinit();
            const again = try zerde.cbor.parseSliceWith(Framed, allocator, det.written(), .{}, .{ .mode = .strict });
            defer zerde.free(allocator, again);
            try std.testing.expectEqualSlices(u8, canonical, again.meta.bytes);
        } else |err| try std.testing.expectEqual(error.UnexpectedTag, err);
    }
    // Extras are one Raw: the same rule.
    const loose = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'z', 0x18, 0x01 };
    const kept = try zerde.cbor.parseSlice(WithExtras, allocator, &loose);
    defer zerde.free(allocator, kept);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, kept, .{}, .{ .deterministic = true }));
    const canonical = try zerde.cbor.canonicalize(allocator, kept.rest.bytes);
    defer allocator.free(canonical);
    var det = try writeCbor(WithExtras{ .id = 1, .name = "n", .rest = .{ .bytes = canonical } }, .{}, .{ .deterministic = true });
    defer det.deinit();
    const strict_read = try zerde.cbor.parseSliceWith(WithExtras, allocator, det.written(), .{}, .{ .mode = .strict });
    defer zerde.free(allocator, strict_read);
    try std.testing.expectEqual(@as(u8, 1), strict_read.id);
}

test "canonicalize gives the deterministic form, and refuses what has none" {
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = &.{ 0x18, 0x01 }, .out = &.{0x01} },
        .{ .in = &.{ 0x9f, 0x01, 0xff }, .out = &.{ 0x81, 0x01 } },
        .{ .in = &.{ 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0 }, .out = &.{ 0xf9, 0x3c, 0x00 } },
        .{ .in = &.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 }, .out = &.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 } }, // 100000.0 needs a single
        .{ .in = &.{ 0xf9, 0x7e, 0x01 }, .out = &.{ 0xf9, 0x7e, 0x00 } }, // a NaN with a payload
        .{ .in = &.{ 0xfb, 0x7f, 0xf0, 0, 0, 0, 0, 0, 0 }, .out = &.{ 0xf9, 0x7c, 0x00 } }, // infinity
        .{ .in = &.{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 }, .out = &.{ 0xa2, 0x61, 'a', 0x02, 0x61, 'b', 0x01 } },
        .{ .in = &.{ 0xbf, 0x61, 'a', 0x7f, 0x61, 'x', 0x61, 'y', 0xff, 0xff }, .out = &.{ 0xa1, 0x61, 'a', 0x62, 'x', 'y' } },
        .{ .in = &.{ 0xa2, 0x62, 'b', 'b', 0x01, 0x61, 'c', 0x02 }, .out = &.{ 0xa2, 0x61, 'c', 0x02, 0x62, 'b', 'b', 0x01 } },
        // The canonical form is what a strict read accepts, so it is its own canonical form.
        .{ .in = &.{ 0xa1, 0x61, 'a', 0xf9, 0x3c, 0x00 }, .out = &.{ 0xa1, 0x61, 'a', 0xf9, 0x3c, 0x00 } },
    };
    for (cases) |case| {
        const got = try zerde.cbor.canonicalize(allocator, case.in);
        defer allocator.free(got);
        try std.testing.expectEqualSlices(u8, case.out, got);
        // Strict mode accepts what it gives.
        var d = try zerde.cbor.pullReader(allocator, got, .{ .mode = .strict });
        defer d.deinit();
        while (try d.next()) |_| {}
    }
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.canonicalize(allocator, &.{ 0xc1, 0x01 }));
    try std.testing.expectError(error.DuplicateField, zerde.cbor.canonicalize(allocator, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 }));
    try std.testing.expectError(error.TrailingCharacters, zerde.cbor.canonicalize(allocator, &.{ 0x01, 0x02 }));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.cbor.canonicalize(allocator, &.{ 0x82, 0x01 }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.canonicalize(allocator, &.{ 0x61, 0xff }));
    try std.testing.expectError(error.TrailingCharacters, zerde.cbor.validate(allocator, &.{ 0x01, 0x02 }));
    try zerde.cbor.validate(allocator, &.{ 0xc1, 0x01 });
}

test "the value writer puts a Raw in canonical form when deterministic, and checks it either way" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var det = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
    defer det.deinit();
    try det.beginArray();
    try det.writeRaw(&.{ 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0 });
    try det.writeRaw(&.{ 0xbf, 0x61, 'b', 0x01, 0x61, 'a', 0x02, 0xff });
    try std.testing.expectError(error.UnexpectedTag, det.writeRaw(&.{ 0xc1, 0x01 }));
    try std.testing.expectError(error.UnexpectedEndOfInput, det.writeRaw(&.{0x82}));
    try det.endArray();
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0xf9, 0x3c, 0x00, 0xa2, 0x61, 'a', 0x02, 0x61, 'b', 0x01 }, out.written());
    out.clearRetainingCapacity();
    var plain = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer plain.deinit();
    try plain.writeRaw(&.{ 0xc1, 0x18, 0x01 });
    try std.testing.expectEqualSlices(u8, &.{ 0xc1, 0x18, 0x01 }, out.written());
    try std.testing.expectError(error.DuplicateField, plain.writeRaw(&.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 }));
}

test "a JSON encode hook meets its lengths, and checks text and raw values" {
    const S = struct {
        fn two(e: anytype) !void {
            try e.beginArray(2);
            try e.writeInt(1);
            try e.endArray();
        }
        fn extra(e: anytype) !void {
            try e.beginArray(1);
            try e.writeInt(1);
            try e.writeInt(2);
        }
        fn exact(e: anytype) !void {
            try e.beginMap(1);
            try e.writeText("k");
            try e.writeInt(2);
            try e.endMap();
        }
        fn nothing(e: anytype) !void {
            _ = e;
        }
        fn twice(e: anytype) !void {
            try e.writeInt(1);
            try e.writeInt(2);
        }
        fn rawBad(e: anytype) !void {
            try e.writeRaw("[1,");
        }
        fn rawText(e: anytype) !void {
            try e.writeRaw("\"\xff\"");
        }
        fn rawEscape(e: anytype) !void {
            try e.writeRaw("\"\\q\"");
        }
        fn rawSurrogate(e: anytype) !void {
            try e.writeRaw("\"\\ud800\"");
        }
        fn rawTrailing(e: anytype) !void {
            try e.writeRaw("1 2");
        }
        fn rawGood(e: anytype) !void {
            try e.writeRaw(" {\"a\":[1,\"\\u00e9\\ud83d\\ude00\"]} ");
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{
        .{ S.two, error.LengthMismatch },
        .{ S.extra, error.LengthMismatch },
        .{ S.nothing, error.LengthMismatch },
        .{ S.twice, error.LengthMismatch },
        .{ S.rawBad, error.UnexpectedEndOfInput },
        .{ S.rawText, error.InvalidUtf8 },
        .{ S.rawEscape, error.InvalidStringEscape },
        .{ S.rawSurrogate, error.InvalidUnicodeSurrogate },
        .{ S.rawTrailing, error.TrailingCharacters },
    }) |case| {
        out.clearRetainingCapacity();
        try std.testing.expectError(case[1], zerde.serializeWith(zerde.json, &out.writer, Scripted(case[0]){}, .{}, .{}));
    }
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Scripted(S.exact){}, .{}, .{});
    try std.testing.expectEqualStrings("{\"k\":2}", out.written());
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Scripted(S.rawGood){}, .{}, .{});
}

test "raw items are checked in full: keys in order, chunks, depth, escapes, extras" {
    // CBOR: a deterministic write refuses a repeated or unordered key in a raw map.
    const dup_key = [_]u8{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 };
    const unordered = [_]u8{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ dup_key, unordered }) |bytes| {
        out.clearRetainingCapacity();
        try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, Framed{ .id = 1, .meta = .{ .bytes = &bytes } }, .{}, .{ .deterministic = true }));
    }
    // A chunk of another kind, and a chunk that is itself indefinite, are not a string.
    inline for (.{ &[_]u8{ 0x7f, 0x41, 'a', 0xff }, &[_]u8{ 0x5f, 0x61, 'a', 0xff }, &[_]u8{ 0x7f, 0x7f, 0xff, 0xff } }) |bytes| {
        out.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidStringChunk, zerde.serializeWith(zerde.cbor, &out.writer, Framed{ .id = 1, .meta = .{ .bytes = bytes } }, .{}, .{}));
    }
    // 129 arrays are too deep for any reader of this library; 128 are not.
    const deep = try nestedCbor(129, 0x81);
    defer allocator.free(deep);
    out.clearRetainingCapacity();
    try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, Framed{ .id = 1, .meta = .{ .bytes = deep } }, .{}, .{}));

    // The key buffer is freed as each nested map closes: many nests of long keys fit.
    const Many = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.beginMap(40);
            for (0..40) |index| {
                try encoder.writeInt(@intCast(index));
                try encoder.beginMap(1);
                try encoder.writeText(&@as([300]u8, @splat('k')));
                try encoder.writeNull();
                try encoder.endMap();
            }
            try encoder.endMap();
        }
    };
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, Many{}, .{}, .{ .deterministic = true });
    // Maps in an array: each frees its keys too.
    const InArray = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.beginArray(40);
            for (0..40) |_| {
                try encoder.beginMap(1);
                try encoder.writeText(&@as([300]u8, @splat('k')));
                try encoder.writeNull();
                try encoder.endMap();
            }
            try encoder.endArray();
        }
    };
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, InArray{}, .{}, .{ .deterministic = true });

    // JSON: a raw value is checked wherever it is written.
    out.clearRetainingCapacity();
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.serializeWith(zerde.json, &out.writer, FramedJson{ .id = 1, .meta = .{ .bytes = "[1," } }, .{}, .{}));
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, WithExtrasJson{ .id = 1, .name = "n", .rest = .{ .bytes = "{\"a\":\"\xff\"}" } }, .{}, .{}));
    var json = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer json.deinit();
    try std.testing.expectError(error.UnexpectedEndOfInput, json.writeRaw("[1,"));
    const S = struct {
        fn lowSurrogate(e: anytype) !void {
            try e.writeRaw("\"\\udc00\"");
        }
        fn unpairedHigh(e: anytype) !void {
            try e.writeRaw("\"\\ud800\\u0041\"");
        }
        fn control(e: anytype) !void {
            try e.writeRaw("\"a\x01\"");
        }
        fn shortMap(e: anytype) !void {
            try e.beginMap(2);
            try e.writeText("k");
            try e.writeNull();
            try e.endMap();
        }
        fn emptyMapKey(e: anytype) !void {
            try e.beginMap(0);
            try e.writeText("k");
        }
    };
    inline for (.{
        .{ S.lowSurrogate, error.InvalidUnicodeSurrogate },
        .{ S.unpairedHigh, error.InvalidUnicodeSurrogate },
        .{ S.control, error.InvalidStringCharacter },
        .{ S.shortMap, error.LengthMismatch },
        .{ S.emptyMapKey, error.LengthMismatch },
    }) |case| {
        out.clearRetainingCapacity();
        try std.testing.expectError(case[1], zerde.serializeWith(zerde.json, &out.writer, Scripted(case[0]){}, .{}, .{}));
    }
}

// ---- text known to be valid is not checked again ----------------------------------------------------------

test "trusted_text skips the UTF-8 check on read, in both formats, and nothing else" {
    const Text = struct { s: []const u8 };
    const cbor_plain = [_]u8{ 0xa1, 0x61, 's', 0x62, 'a', 0xff };
    const cbor_chunked = [_]u8{ 0xa1, 0x61, 's', 0x7f, 0x61, 0xff, 0xff };
    inline for (.{ &cbor_plain, &cbor_chunked }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, input));
        const parsed = try zerde.cbor.parseSliceWith(Text, allocator, input, .{}, .{ .trusted_text = true });
        defer zerde.free(allocator, parsed);
        try std.testing.expect(std.mem.indexOfScalar(u8, parsed.s, 0xff) != null);
    }
    const aliased = try zerde.cbor.parseSliceAliasedWith(Text, allocator, &cbor_plain, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0xff }, aliased.s);
    // A read from a stream copies the input and still skips the check.
    var stream: std.Io.Reader = .fixed(&cbor_plain);
    const streamed = try zerde.cbor.deserializeWith(Text, allocator, &stream, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, streamed);
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0xff }, streamed.s);
    // Strict mode still refuses the other things it refuses, and a text key is read too.
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Text, allocator, &.{ 0xbf, 0x61, 's', 0x61, 'a', 0xff }, .{}, .{ .trusted_text = true, .mode = .strict }));
    const skipped = try zerde.cbor.parseSliceWith(Text, allocator, &.{ 0xa2, 0x61, 's', 0x61, 'a', 0x62, 'x', 0xff, 0x00 }, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, skipped);
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, &.{ 0xa2, 0x61, 's', 0x61, 'a', 0x62, 'x', 0xff, 0x00 }));
    // The pull reader and Raw take it too.
    var pull = try zerde.cbor.pullReader(allocator, &cbor_plain, .{ .trusted_text = true });
    defer pull.deinit();
    while (try pull.next()) |_| {}
    const Held = struct { s: zerde.cbor.Raw };
    const raw = try zerde.cbor.parseSliceWith(Held, allocator, &cbor_plain, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, raw);

    // JSON: plain and escaped runs.
    const plain = "{\"s\":\"a\xff\"}";
    const escaped = "{\"s\":\"\\n\xff\\t\"}";
    inline for (.{ plain, escaped }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.json.parseSlice(Text, allocator, input));
        const parsed = try zerde.json.parseSliceWith(Text, allocator, input, .{}, .{ .trusted_text = true });
        defer zerde.free(allocator, parsed);
        try std.testing.expect(std.mem.indexOfScalar(u8, parsed.s, 0xff) != null);
    }
    // Escapes and control characters are still checked.
    try std.testing.expectError(error.InvalidStringEscape, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"\\q\"}", .{}, .{ .trusted_text = true }));
    try std.testing.expectError(error.InvalidStringCharacter, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"\x01\"}", .{}, .{ .trusted_text = true }));
    var json_pull = try zerde.json.pullReader(allocator, plain, .{ .trusted_text = true });
    defer json_pull.deinit();
    while (try json_pull.next()) |_| {}
    // A Raw written back is checked in full, trusted or not.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, FramedJson{ .id = 1, .meta = .{ .bytes = "\"\xff\"" } }, .{}, .{ .trusted_text = true }));
}

test "trusted_text skips the UTF-8 check of the chunks of an indefinite-length text key" {
    const Text = struct { s: []const u8 };
    // The unknown key is the chunk 0xff, in an indefinite-length text string; the known key follows.
    const input = [_]u8{ 0xa2, 0x7f, 0x61, 0xff, 0xff, 0x01, 0x61, 's', 0x61, 'a' };
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, &input));
    const parsed = try zerde.cbor.parseSliceWith(Text, allocator, &input, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqualSlices(u8, "a", parsed.s);
}

test "trusted_text skips the UTF-8 check on write" {
    const Text = struct { s: []const u8 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 's', 0x61, 0xff, 0xff }, out.written());
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, "{\"s\":\"\xff\"}", out.written());
    // The value writers and the hook encoders follow the config too.
    out.clearRetainingCapacity();
    var cbor = zerde.cbor.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer cbor.deinit();
    try cbor.writeText("\xff");
    var checking = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer checking.deinit();
    try std.testing.expectError(error.InvalidUtf8, checking.writeText("\xff"));
    var json = zerde.json.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer json.deinit();
    try json.writeText("\xff");
    const Hook = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.writeText("\xff");
        }
    };
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, Hook{}, .{}, .{ .trusted_text = true });
    try zerde.serializeWith(zerde.json, &out.writer, Hook{}, .{}, .{ .trusted_text = true });
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Hook{}, .{}, .{}));
}

// ---- bounds on the elements of an array --------------------------------------------------------------------

const Elems = struct {
    keys: []const []const u8,
    spans: []const u16,
    grid: []const []const u16,
    maybe: ?[]const u16 = null,

    pub const serde = .{ .fields = .{
        .keys = .{ .max_len = 3, .elem = .{ .min_len = 1, .max_len = 4 } },
        .spans = .{ .elem = .{ .min = 1, .max = 100 } },
        .grid = .{ .max_len = 2, .elem = .{ .max_len = 2, .elem = .{ .max = 9 } } },
        .maybe = .{ .elem = .{ .max = 5 } },
    } };
};

fn expectElems(comptime format: type, comptime encode: anytype, comptime err: ?anyerror, value: Elems) !void {
    var out = try encode(value, .{}, .{});
    defer out.deinit();
    if (err) |expected| {
        try std.testing.expectError(expected, format.parseSlice(Elems, allocator, out.written()));
    } else {
        const parsed = try format.parseSlice(Elems, allocator, out.written());
        zerde.free(allocator, parsed);
    }
}

test "bounds on elements are checked for every element, in both formats" {
    const ok = Elems{ .keys = &.{ "a", "abcd" }, .spans = &.{ 1, 100 }, .grid = &.{ &.{ 1, 9 }, &.{} }, .maybe = &.{ 5, 0 } };
    inline for (.{ .{ zerde.cbor, writeCbor }, .{ zerde.json, writeJson } }) |pair| {
        try expectElems(pair[0], pair[1], null, ok);
        var bad = ok;
        bad.keys = &.{ "a", "abcde" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.keys = &.{ "a", "" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.keys = &.{ "a", "b", "c", "d" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.spans = &.{ 1, 0 };
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.spans = &.{ 101, 5 };
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.grid = &.{ &.{ 1, 2, 3 }, &.{} };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.grid = &.{&.{10}};
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.maybe = &.{6};
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.maybe = null;
        try expectElems(pair[0], pair[1], null, bad);
    }
}

test "an element bound stops an oversized element before it is joined or allocated" {
    const Capped = struct {
        keys: []const []const u8,
        pub const serde = .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } };
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'k', 'e', 'y', 's', 0x81, 0x7f });
    for (0..64) |_| try input.appendSlice(allocator, &.{ 0x64, 'a', 'b', 'c', 'd' });
    try input.append(allocator, 0xff);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Capped, failing.allocator(), input.items));
    try std.testing.expect(failing.allocated_bytes <= 32);
    // The call site can bound the elements too, and a read without bounds is unaffected.
    const Plain = struct { keys: []const []const u8 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(Plain, allocator, "{\"keys\":[\"abc\"]}", .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } }, .{}));
    const free = try zerde.json.parseSlice(Plain, allocator, "{\"keys\":[\"abc\"]}");
    zerde.free(allocator, free);
    // A struct check still runs after element bounds, and reflection reports them.
    const info = comptime zerde.reflect.fields(Elems, .{});
    try std.testing.expect(info[0].bounds.elem.?.max_len == 4);
    try std.testing.expect(info[2].bounds.elem.?.elem.?.max.? == 9);
    try std.testing.expect(info[3].bounds.elem.?.max.? == 5);
}

test "element bounds also apply in formats that state a length without a closing check" {
    const Short = struct {
        keys: []const []const u8,
        pub const serde = .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } };
    };
    inline for (.{ zerde.bson, zerde.msgpack, zerde.yaml, zerde.toml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, Short{ .keys = &.{ "ab", "c" } }, .{}, .{});
        const ok = try Format.parseSlice(Short, allocator, out.written());
        zerde.free(allocator, ok);
        out.clearRetainingCapacity();
        try zerde.serializeWith(Format, &out.writer, Short{ .keys = &.{ "ab", "cde" } }, .{}, .{});
        try std.testing.expectError(error.LengthOutOfBounds, Format.parseSlice(Short, allocator, out.written()));
    }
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
    var strict_pull = try zerde.cbor.pullReader(allocator, &.{ 0x82, 0x18, 0x01, 0x02 }, .{ .mode = .strict });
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

/// The profile of a metadata map: text keys, values that are scalars or arrays of scalars, finite floats.
fn checkMetaCbor(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    var reader = try zerde.cbor.pullReader(gpa, bytes, .{});
    defer reader.deinit();
    if ((try reader.next()).? != .map_begin) return error.BadMeta;
    while (try reader.next()) |event| {
        switch (event) {
            .map_end => return,
            .text => {},
            else => return error.BadMeta,
        }
        const value = (try reader.next()).?;
        switch (value) {
            .float => |f| if (!std.math.isFinite(f)) return error.BadMeta,
            .array_begin => while (try reader.next()) |item| {
                switch (item) {
                    .array_end => break,
                    .array_begin, .map_begin => return error.BadMeta,
                    .float => |f| if (!std.math.isFinite(f)) return error.BadMeta,
                    else => {},
                }
            },
            .map_begin => return error.BadMeta,
            else => {},
        }
    }
}

fn checkMetaJson(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    var reader = try zerde.json.pullReader(gpa, bytes, .{});
    defer reader.deinit();
    if ((try reader.next()).? != .map_begin) return error.BadMeta;
    while (try reader.next()) |event| {
        if (event == .map_end) return;
        const value = (try reader.next()).?;
        switch (value) {
            .array_begin => while (try reader.next()) |item| {
                switch (item) {
                    .array_end => break,
                    .array_begin, .map_begin => return error.BadMeta,
                    else => {},
                }
            },
            .map_begin => return error.BadMeta,
            else => {},
        }
    }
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

// ---- fixed-layout wire types generated from a schema ------------------------------------------------------

const wire = zerde.wire;

const WireLevel = enum(u8) { low = 1, high = 7 };

const WireRecord = struct {
    key: zerde.ByteString,
    kind: []const u8,
    revision: u64,
    meta: []const u8,
    note: ?zerde.ByteString = null,
    level: WireLevel,
    ratio: f32,
    flag: bool,
    pub const serde = .{
        .deny_unknown_fields = true,
        .enum_repr = .integer,
        .fields = .{
            .key = .{ .max_len = 8 },
            .kind = .{ .min_len = 1, .max_len = 16 },
            .meta = .{ .max_len = 16 },
            .note = .{ .optional = .absent, .max_len = 8 },
        },
    };
};

const WireEffect = union(enum) {
    put: WireRecord,
    delete: zerde.ByteString,
    noop,
};

const WireMsg = struct {
    id: [4]u8,
    effects: []const WireEffect,
    grid: []const []const u16,
    pair: [2]u16,
    first: ?WireEffect = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .effects = .{ .max_len = 4 },
        .grid = .{ .max_len = 3, .elem = .{ .max_len = 4 } },
        .first = .{ .optional = .absent },
    } };
};

/// The limits `WireMsg` needs for an arena bound: its bytes are bounded by field, strings by the config.
const wire_read_cfg = .{ .max_string_len = 64, .max_items = 256 };

/// A region that holds the input and the arena, so every span is an offset into it from its start.
const Region = struct {
    bytes: [65536]u8 align(16) = undefined,
    parts: [1][]const u8 = undefined,

    fn base(self: *Region) usize {
        return @intFromPtr(&self.bytes);
    }

    fn memory(self: *Region) wire.Memory {
        self.parts[0] = &self.bytes;
        return .{ .base = self.base(), .regions = &self.parts };
    }
};

fn sampleMsg() WireMsg {
    const efs = [_]WireEffect{
        .{ .put = .{ .key = .{ .bytes = "k1" }, .kind = "note", .revision = 9, .meta = "m", .note = .{ .bytes = "n" }, .level = .high, .ratio = 0.5, .flag = true } },
        .{ .delete = .{ .bytes = "gone" } },
        .noop,
        .{ .put = .{ .key = .{ .bytes = "k2" }, .kind = "x", .revision = 1, .meta = "m", .note = null, .level = .low, .ratio = -1, .flag = false } },
    };
    const grid = [_][]const u16{ &.{ 1, 2 }, &.{}, &.{3} };
    return .{ .id = .{ 1, 2, 3, 4 }, .effects = &efs, .grid = &grid, .pair = .{ 5, 6 }, .first = .noop };
}

test "a wire type has the layout of C, and describe says where every member is" {
    const W = wire.Wire(WireMsg);
    const node = comptime wire.describe(WireMsg, .{});
    try std.testing.expectEqual(@as(usize, @sizeOf(W)), node.size);
    try std.testing.expectEqual(@as(usize, @offsetOf(W, "effects")), node.members[1].offset);
    try std.testing.expectEqual(@as(usize, @offsetOf(W, "pair")), node.members[3].offset);
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(wire.Span));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(wire.Span, "len"));
    // The union: tag at 0 and the payload after it.
    const Effect = wire.Wire(WireEffect);
    const effect = comptime wire.describe(WireEffect, .{});
    try std.testing.expectEqual(@as(usize, @offsetOf(Effect, "payload")), effect.value_offset);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Effect, "tag"));
    try std.testing.expectEqual(@as(usize, 3), effect.members.len);
    try std.testing.expectEqual(@as(usize, 0), effect.members[2].node.size);
    try std.testing.expectEqualStrings("delete", effect.members[1].wire.text);
    // An optional is a presence byte, then the value.
    const opt = comptime wire.describe(?u32, .{});
    try std.testing.expectEqual(@as(usize, 4), opt.value_offset);
    try std.testing.expectEqual(@as(usize, 8), opt.size);
    // A union with no payload at all still has a payload member, so tag and payload are always there.
    const Bare = union(enum) { a, b };
    try std.testing.expect(@hasField(wire.Wire(Bare), "payload"));
}

test "an enum is an integer of a width an extern struct accepts, whatever its tag type is" {
    // enum { a, b, c } has the tag type u2, which an extern struct refuses; negative values are signed.
    const Small = enum { a, b, c };
    const Neg = enum(i16) { down = -3, up = 5 };
    const Wide = enum(u32) { big = 70000 };
    const Holder = struct { s: Small, n: Neg, w: Wide, count: u32 };
    try std.testing.expect(wire.Wire(Small) == u8);
    try std.testing.expect(wire.Wire(Neg) == i8);
    try std.testing.expect(wire.Wire(Wide) == u32);
    const node = comptime wire.describe(Holder, .{});
    try std.testing.expectEqual(@as(usize, 4), node.members[3].offset - node.members[2].offset);
    var arena_buffer: [256]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&arena_buffer);
    var region: Region = .{};
    const mem = region.memory();
    const w = try wire.toWire(Holder, arena.allocator(), mem.base, .{ .s = .c, .n = .down, .w = .big, .count = 1 });
    try std.testing.expectEqual(@as(u8, 2), w.s);
    try std.testing.expectEqual(@as(i8, -3), w.n);
    const back = try wire.fromWire(Holder, null, arena.allocator(), mem, w);
    try std.testing.expectEqual(Small.c, back.s);
    try std.testing.expectEqual(Neg.down, back.n);
    // A value that is no variant, including one that does not fit the tag type.
    var bad = w;
    bad.s = 3;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
    // 4 does not fit the two bits of Small's tag type, though its low bits name a variant.
    bad = w;
    bad.s = 4;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
    bad = w;
    bad.n = 100;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
}

fn expectSampleDecoded(mem: wire.Memory, w: wire.Wire(WireMsg)) !void {
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &w.id);
    try std.testing.expectEqual(@as([2]u16, .{ 5, 6 }), w.pair);
    try std.testing.expectEqual(@as(u8, 1), w.first.present);
    try std.testing.expectEqual(@as(u8, 2), w.first.value.tag);
    // The effects span points at four contiguous wire effects.
    try std.testing.expectEqual(@as(u32, 4), w.effects.len);
    const Effect = wire.Wire(WireEffect);
    const effects = try mem.listOf(Effect, w.effects);
    try std.testing.expectEqual(@as(u8, 0), effects[0].tag);
    const put = effects[0].payload.put;
    try std.testing.expectEqualStrings("k1", try mem.bytesOf(put.key));
    try std.testing.expectEqualStrings("note", try mem.bytesOf(put.kind));
    try std.testing.expectEqual(@as(u64, 9), put.revision);
    try std.testing.expectEqualStrings("m", try mem.bytesOf(put.meta));
    try std.testing.expectEqual(@as(u8, 1), put.note.present);
    try std.testing.expectEqualStrings("n", try mem.bytesOf(put.note.value));
    try std.testing.expectEqual(@as(u8, 7), put.level);
    try std.testing.expectEqual(@as(f32, 0.5), put.ratio);
    try std.testing.expectEqual(@as(u8, 1), put.flag);
    try std.testing.expectEqual(@as(u8, 1), effects[1].tag);
    try std.testing.expectEqualStrings("gone", try mem.bytesOf(effects[1].payload.delete));
    try std.testing.expectEqual(@as(u8, 2), effects[2].tag);
    try std.testing.expectEqual(@as(u8, 0), effects[3].payload.put.note.present);
    try std.testing.expectEqual(@as(f32, -1), effects[3].payload.put.ratio);
    // Arrays of arrays: spans of spans.
    try std.testing.expectEqual(@as(u32, 3), w.grid.len);
    const grid = try mem.listOf(wire.Span, w.grid);
    try std.testing.expectEqual(@as(u32, 2), grid[0].len);
    try std.testing.expectEqual(@as(u32, 0), grid[1].len);
    const inner = try mem.listOf(u16, grid[0]);
    try std.testing.expectEqual(@as(u16, 2), inner[1]);
}

test "a message decodes into its wire layout, in CBOR and in JSON, and encodes back to the same bytes" {
    const msg = sampleMsg();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const write_cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
        try zerde.serializeWith(Format, &out.writer, msg, .{}, write_cfg);
        var region: Region = .{};
        const len = out.written().len;
        @memcpy(region.bytes[0..len], out.written());
        var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
        const read_cfg = if (Format == zerde.cbor) .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 256 } else wire_read_cfg;
        const w = try wire.decode(Format, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, read_cfg);
        const mem = region.memory();
        try expectSampleDecoded(mem, w);

        // And back: the same bytes.
        var again: std.Io.Writer.Allocating = .init(allocator);
        defer again.deinit();
        var scratch: [4096]u8 = undefined;
        var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
        try wire.encode(Format, WireMsg, &scratch_arena, mem, w, &again.writer, .{}, write_cfg, read_cfg);
        try std.testing.expectEqualSlices(u8, out.written(), again.written());
        // The scratch arena is put back.
        try std.testing.expectEqual(@as(usize, 0), scratch_arena.end_index);
    }
}

fn repeatText(w: *std.Io.Writer, text: []const u8, count: usize) !void {
    for (0..count) |_| try w.writeAll(text);
}

test "the arena bound holds for the worst input, escapes and all, and a decode puts the arena back on an error" {
    const bound = comptime wire.maxArenaSize(zerde.json, WireMsg, .{}, wire_read_cfg);
    // Four put effects with the longest strings the bounds allow, escaped in JSON so each is copied.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    const w = &json.writer;
    try w.writeAll("{\"id\":\"abcd\",\"effects\":[");
    for (0..4) |index| {
        if (index != 0) try w.writeAll(",");
        try w.writeAll("{\"put\":{\"key\":\"");
        try repeatText(w, "\\n", 4);
        try w.writeAll("\",\"kind\":\"");
        try repeatText(w, "\\t", 8);
        try w.writeAll("\",\"revision\":1,\"meta\":\"");
        try repeatText(w, "\\n", 8);
        try w.writeAll("\",\"note\":\"");
        try repeatText(w, "\\r", 4);
        try w.writeAll("\",\"level\":7,\"ratio\":1.5,\"flag\":true}}");
    }
    try w.writeAll("],\"grid\":[[1,2,3,4],[1,2,3,4],[1,2,3,4]],\"pair\":[1,2],\"first\":{\"put\":{\"key\":\"a\",\"kind\":\"b\",\"revision\":1,\"meta\":\"c\",\"level\":1,\"ratio\":0,\"flag\":false}}}");
    var region: Region = .{};
    const len = json.written().len;
    try std.testing.expect(len + bound < region.bytes.len);
    @memcpy(region.bytes[0..len], json.written());
    // Exactly the bound is enough.
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..][0..bound]);
    const decoded = try wire.decode(zerde.json, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, wire_read_cfg);
    try std.testing.expectEqual(@as(u32, 4), decoded.effects.len);
    try std.testing.expect(arena.end_index <= bound);
    // The escaped strings are in the arena, not the input, and the whole of it is reachable through the memory.
    const effects = try region.memory().listOf(wire.Wire(WireEffect), decoded.effects);
    const key = try region.memory().bytesOf(effects[0].payload.put.key);
    try std.testing.expectEqualStrings("\n\n\n\n", key);
    try std.testing.expect(@intFromPtr(key.ptr) >= @intFromPtr(&region.bytes[len]));

    // A failed decode leaves the arena as it found it.
    arena.reset();
    _ = try arena.allocator().alloc(u8, 8);
    const before = arena.end_index;
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.json, WireMsg, &arena, region.base(), "{\"id\":\"abcd\",\"effects\":[\"noop\",\"noop\",\"noop\",\"noop\",\"noop\"],\"grid\":[],\"pair\":[1,2]}", .{}, wire_read_cfg));
    try std.testing.expectEqual(before, arena.end_index);
}

test "a list of scalars is not copied into the wire layout" {
    const Scalars = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 100 } } };
    };
    var region: Region = .{};
    const input = "{\"xs\":[1,2,3]}";
    @memcpy(region.bytes[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    const w = try wire.decode(zerde.json, Scalars, &arena, region.base(), region.bytes[0..input.len], .{}, .{});
    // The span points at the array the typed read made, and nothing else was allocated for it.
    const xs = try region.memory().listOf(u32, w.xs);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, xs);
    // The conversions copy nothing for it, either way.
    const values = [_]u32{ 4, 5, 6 };
    var scratch: [64]u8 align(16) = undefined;
    var none = std.heap.FixedBufferAllocator.init(&scratch);
    const span = try wire.toWire([]const u32, none.allocator(), @intFromPtr(&values), &values);
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 3 }, span);
    const back = try wire.fromWire([]const u32, null, none.allocator(), .{ .base = @intFromPtr(&values), .regions = &.{std.mem.sliceAsBytes(&values)} }, span);
    try std.testing.expectEqual(@intFromPtr(&values), @intFromPtr(back.ptr));
    try std.testing.expectEqual(@as(usize, 0), none.end_index);
    // And the arena bound counts only the typed array: the capacities an array list grows through (33, 83 and 158 items
    // of 4 bytes, each with up to 3 bytes of alignment), the copy to its exact size, and the slack.
    try std.testing.expectEqual(@as(usize, 1764), wire.maxArenaSize(zerde.json, Scalars, .{}, .{}));
}

// ---- the wire decode is the typed walk, with no typed value between ---------------------------------------

const WireChecked = struct {
    lo: u8,
    label: []const u8,
    hi: u8 = 9,
    tail: ?u8,
    opts: []const ?u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .label = .{ .max_len = 8 }, .opts = .{ .max_len = 4 } } };

    pub fn check(self: WireChecked) error{Invalid}!void {
        if (self.lo > self.hi) return error.Invalid;
    }
};

fn decodeChecked(arena: *std.heap.FixedBufferAllocator, region: *Region, input: []const u8) !wire.Wire(WireChecked) {
    @memcpy(region.bytes[0..input.len], input);
    return wire.decode(zerde.json, WireChecked, arena, region.base(), region.bytes[0..input.len], .{}, .{});
}

test "wire.decode applies the typed layer's rules: defaults, optionals, a struct's check, unknown, repeated and missing fields" {
    var region: Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    // A default fills `hi`, an absent optional is absent.
    const ok = try decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[]}");
    try std.testing.expectEqual(@as(u8, 1), ok.lo);
    try std.testing.expectEqual(@as(u8, 9), ok.hi);
    try std.testing.expectEqual(@as(u8, 0), ok.tail.present);
    try std.testing.expectEqualStrings("x", try region.memory().bytesOf(ok.label));
    const named = try decodeChecked(&arena, &region, "{\"tail\":4,\"lo\":2,\"label\":\"y\",\"hi\":3,\"opts\":[]}");
    try std.testing.expectEqual(@as(u8, 1), named.tail.present);
    try std.testing.expectEqual(@as(u8, 4), named.tail.value);
    try std.testing.expectEqual(@as(u8, 3), named.hi);

    // `check` is the type's own, called on the struct as the typed layer would have built it (its list of optionals
    // is rebuilt for the call), and its error is returned; the arena it rebuilt the struct in is handed back at
    // once, so the decode holds the wire list only, and a failed decode puts the arena back as it was.
    arena.reset();
    const before = arena.end_index;
    try std.testing.expectError(error.Invalid, decodeChecked(&arena, &region, "{\"lo\":10,\"label\":\"x\",\"opts\":[1,null]}"));
    try std.testing.expectEqual(before, arena.end_index);
    _ = try decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[1,null]}");
    try std.testing.expectEqual(before + 2 * @sizeOf(wire.Opt(u8)), arena.end_index);

    try std.testing.expectError(error.UnknownField, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[],\"z\":1}"));
    try std.testing.expectError(error.DuplicateField, decodeChecked(&arena, &region, "{\"lo\":1,\"lo\":2,\"label\":\"x\",\"opts\":[]}"));
    try std.testing.expectError(error.MissingField, decodeChecked(&arena, &region, "{\"lo\":1,\"opts\":[]}"));
    try std.testing.expectError(error.LengthOutOfBounds, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"123456789\",\"opts\":[]}"));
    try std.testing.expectError(error.LengthOutOfBounds, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[1,1,1,1,1]}"));
}

const WireList = struct {
    effects: []const WireEffect,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .effects = .{ .max_len = 8 } } };
};

test "a strict decode of a list of unions allocates the wire array and nothing else" {
    const input = [_]u8{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x83, 0x64, 'n', 'o', 'o', 'p', 0x64, 'n', 'o', 'o', 'p', 0x64, 'n', 'o', 'o', 'p' };
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .max_items = 16, .max_string_len = 64 };
    const w = try wire.decode(zerde.cbor, WireList, &arena, region.base(), region.bytes[0..input.len], .{}, cfg);
    try std.testing.expectEqual(@as(u32, 3), w.effects.len);
    // The three elements, at their wire size: no typed array before them (a typed `WireEffect` is larger than its
    // wire form, and the decode used to hold both).
    try std.testing.expectEqual(3 * @sizeOf(wire.Wire(WireEffect)), arena.end_index);
    const effects = try region.memory().listOf(wire.Wire(WireEffect), w.effects);
    for (effects) |effect| try std.testing.expectEqual(@as(u8, 2), effect.tag);
    try std.testing.expect(arena.end_index <= comptime wire.maxArenaSize(zerde.cbor, WireList, .{}, cfg));
}

// ---- a decode into the caller's regions, with scratch of a size known at compile time -------------------------

test "decodeInto gives the value of decode, with regions of exactly regionSizes and no allocator" {
    const msg = sampleMsg();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const write_cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
        try zerde.serializeWith(Format, &out.writer, msg, .{}, write_cfg);
        const read_cfg = if (Format == zerde.cbor) .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 256 } else wire_read_cfg;
        const sizes = comptime wire.regionSizes(Format, WireMsg, .{}, read_cfg);
        // The two regions are the one arena of `maxArenaSize`, and a strict CBOR read and a JSON read keep no scratch.
        try std.testing.expectEqual(wire.maxArenaSize(Format, WireMsg, .{}, read_cfg), sizes.output + sizes.scratch);
        try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
        var region: Region = .{};
        const len = out.written().len;
        @memcpy(region.bytes[0..len], out.written());
        var scratch: [sizes.scratch]u8 align(16) = undefined;
        const decoded = try wire.decodeInto(Format, WireMsg, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..len], .{}, read_cfg);
        try expectSampleDecoded(region.memory(), decoded.value);
        try std.testing.expect(decoded.used > 0 and decoded.used <= sizes.output);
        // The same value as the allocator form gives, and the same bytes written back.
        var arena = std.heap.FixedBufferAllocator.init(region.bytes[16384..]);
        const same = try wire.decode(Format, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, read_cfg);
        try std.testing.expectEqual(arena.end_index, decoded.used);
        try std.testing.expectEqual(same.effects.len, decoded.value.effects.len);
        // An output region one byte short is refused, not overrun.
        try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, WireMsg, region.bytes[1024..][0 .. decoded.used - 1], &scratch, region.base(), region.bytes[0..len], .{}, read_cfg));
    }
}

const RawBox = struct {
    r: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
};

test "what a lenient CBOR read keeps goes to the scratch region, which is free afterwards, and the output takes none of it" {
    const sizes = comptime wire.regionSizes(zerde.cbor, RawBox, .{}, .{});
    try std.testing.expectEqual(wire.maxArenaSize(zerde.cbor, RawBox, .{}, .{}), sizes.output + sizes.scratch);
    try std.testing.expectEqual(@as(usize, 256), sizes.output);
    try std.testing.expect(sizes.scratch > 100_000);
    // A raw item of 130 integer keys in descending order: a lenient read records every key to find a repeat.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'r', 0xb8, 130 });
    for (0..130) |index| try input.appendSlice(allocator, &.{ 0x18, @as(u8, @intCast(153 - index)), 0x00 });
    var region: [4096]u8 align(16) = undefined;
    @memcpy(region[0..input.items.len], input.items);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{});
    try std.testing.expectEqual(@as(usize, 0), decoded.used);
    try std.testing.expectEqual(@as(u32, @intCast(input.items.len - 3)), decoded.value.r.len);
    // The scratch is what a read of that item needs: too little is OutOfMemory, and the output is untouched by it.
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], scratch[0..64], @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // A repeat is found through the records, as before.
    input.items[input.items.len - 2] = 0x99;
    @memcpy(region[0..input.items.len], input.items);
    try std.testing.expectError(error.DuplicateField, wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // A strict read needs none.
    try std.testing.expectEqual(@as(usize, 0), wire.regionSizes(zerde.cbor, RawBox, .{}, strict).scratch);
}

const JsonRawBox = struct {
    r: zerde.json.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
};

test "a json.Raw read keeps the names of its objects in the scratch region, as much as regionSizes says, and refuses a repeat" {
    const sizes = comptime wire.regionSizes(zerde.json, JsonRawBox, .{}, .{});
    try std.testing.expectEqual(wire.maxArenaSize(zerde.json, JsonRawBox, .{}, .{}), sizes.output + sizes.scratch);
    // An item of 45 members (the list of names grows to its fourth capacity) of 361 bytes, in a region of exactly that scratch.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"r\":{");
    for (0..45) |index| {
        if (index != 0) try input.append(allocator, ',');
        try input.print(allocator, "\"k{d:0>2}\":0", .{index});
    }
    try input.appendSlice(allocator, "}}");
    var region: [4096]u8 align(16) = undefined;
    @memcpy(region[0..input.items.len], input.items);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{});
    try std.testing.expectEqual(@as(usize, 0), decoded.used);
    try std.testing.expectEqual(@as(u32, @intCast(input.items.len - 6)), decoded.value.r.len);
    // The names are charged to the scratch, not to the output: too little scratch is OutOfMemory.
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], scratch[0..64], @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // The last name repeats the first, and is found with the same scratch.
    input.items[input.items.len - 7] = '0';
    input.items[input.items.len - 6] = '0';
    @memcpy(region[0..input.items.len], input.items);
    try std.testing.expectError(error.DuplicateField, wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
}

// ---- a typed value written in windows, resumably ---------------------------------------------------------------

/// Every window of the resumable write of `value`, joined; each is checked to be no longer than the window and to
/// make progress.
fn writeInWindows(comptime Format: type, comptime T: type, value: T, comptime serde_cfg: anytype, comptime format_cfg: anytype, window_len: usize) ![]u8 {
    var resumed = zerde.resumable.Writer(Format, T, serde_cfg, format_cfg).init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try resumed.fill(value, window);
        try std.testing.expect(filled.len <= window_len);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
        try std.testing.expect(filled.len > 0);
    }
    // After the last window there is nothing more.
    try std.testing.expectEqual(@as(usize, 0), (try resumed.fill(value, window)).len);
    return out.toOwnedSlice(allocator);
}

/// The resumable write equals `serializeWith` for windows of every size from the smallest to a few hundred bytes, and one
/// that holds all of it.
fn expectWindows(comptime Format: type, comptime T: type, value: T, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try zerde.serializeWith(Format, &whole.writer, value, serde_cfg, format_cfg);
    const min = zerde.resumable.Writer(Format, T, serde_cfg, format_cfg).min_window;
    var size: usize = min;
    while (size < min + 300) : (size += 1) {
        const got = try writeInWindows(Format, T, value, serde_cfg, format_cfg, size);
        defer allocator.free(got);
        try std.testing.expectEqualSlices(u8, whole.written(), got);
    }
    const all = try writeInWindows(Format, T, value, serde_cfg, format_cfg, whole.written().len + min);
    defer allocator.free(all);
    try std.testing.expectEqualSlices(u8, whole.written(), all);
}

test "a typed value written in windows is the bytes of the whole write, in JSON and CBOR, for any window" {
    const msg = sampleMsg();
    try expectWindows(zerde.json, WireMsg, msg, .{}, .{});
    try expectWindows(zerde.cbor, WireMsg, msg, .{}, .{});
    try expectWindows(zerde.cbor, WireMsg, msg, .{}, .{ .deterministic = true });
    // Many unions in a row: a window ends after a payload is complete and before the union's closing tokens.
    const Many = struct { v: []const WireEffect };
    var effects: [24]WireEffect = undefined;
    for (&effects, 0..) |*effect, index| effect.* = if (index % 3 == 0) .noop else if (index % 3 == 1) .{ .delete = .{ .bytes = "gone" } } else .{ .put = .{ .key = .{ .bytes = "k" }, .kind = "x", .revision = index, .meta = "m", .note = null, .level = .low, .ratio = 1, .flag = true } };
    try expectWindows(zerde.json, Many, .{ .v = &effects }, .{}, .{});
    try expectWindows(zerde.cbor, Many, .{ .v = &effects }, .{}, .{ .deterministic = true });
    // A union whose payload ends exactly where the window leaves less room than its closing tokens need: padding moves the
    // end of the payload through every position of a window.
    const Tail = struct { ok: bool };
    const Choice = union(enum) { put: Tail, gone: zerde.ByteString };
    const Padded = struct { pad: []const u8, choice: Choice };
    const padding = "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789";
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const min = zerde.resumable.Writer(Format, Padded, .{}, .{}).min_window;
        for (0..padding.len) |pad| {
            inline for (.{ 0, 1, 2 }) |extra| {
                const value: Padded = .{ .pad = padding[0..pad], .choice = if (pad % 2 == 0) .{ .put = .{ .ok = true } } else .{ .gone = .{ .bytes = padding[pad..] } } };
                const got = try writeInWindows(Format, Padded, value, .{}, .{}, min + extra);
                defer allocator.free(got);
                var whole: std.Io.Writer.Allocating = .init(allocator);
                defer whole.deinit();
                try zerde.serializeWith(Format, &whole.writer, value, .{}, .{});
                try std.testing.expectEqualSlices(u8, whole.written(), got);
            }
        }
    }
    // Integer keys, an enum as an integer, optional policies, a union of every payload kind.
    try expectWindows(zerde.cbor, WireMsg, .{ .id = .{ 9, 8, 7, 6 }, .effects = &.{}, .grid = &.{}, .pair = .{ 0, 65535 } }, .{}, .{ .deterministic = true });
}

const Resumed = struct {
    text: []const u8,
    blob: zerde.ByteString,
    tail: ?[]const u8 = null,
    raw: zerde.json.Raw,
    numbers: []const i64,
    pub const serde = .{ .fields = .{ .tail = .{ .optional = .absent } } };
};
const ResumedCbor = struct {
    text: []const u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    nested: []const []const WireEffect,
};

test "a long string, byte string and Raw are written in pieces that never split an escape or a code point apart from the window" {
    // 6,000 bytes of text with every kind of escape and multi-byte characters, in runs.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    const parts = [_][]const u8{ "plain text ", "quote \" and slash \\ ", "tab\t newline\n bell\x07 ", "caf\xc3\xa9 ", "\xe2\x82\xac euro ", "\xf0\x9f\x98\x80 face " };
    var at: usize = 0;
    while (text.items.len < 6000) : (at += 1) try text.appendSlice(allocator, parts[at % parts.len]);
    var blob: [1001]u8 = undefined;
    for (&blob, 0..) |*byte, index| byte.* = @intCast((index * 7 + 3) % 256);
    const numbers = [_]i64{ 1, -2, 300, std.math.maxInt(i64), std.math.minInt(i64) };
    const raw_json = "{ \"a\" : [1, 2, 3], \"b\": \"x\\ny\" }";
    const value: Resumed = .{ .text = text.items, .blob = .{ .bytes = &blob }, .tail = "t\"", .raw = .{ .bytes = raw_json }, .numbers = &numbers };
    // Text as bytes needs UTF-8 for JSON; base64 and base64url for the rest.
    var utf8_blob: [10]u8 = "0123456789".*;
    const as_text: Resumed = .{ .text = text.items, .blob = .{ .bytes = &utf8_blob }, .raw = .{ .bytes = raw_json }, .numbers = &numbers };
    try expectWindows(zerde.json, Resumed, as_text, .{}, .{});
    inline for (.{ zerde.json.BytesEncoding.base64, zerde.json.BytesEncoding.base64url }) |encoding| {
        try expectWindows(zerde.json, Resumed, value, .{}, .{ .bytes = encoding });
        // Blobs of every length mod 3, from empty.
        inline for (.{ 0, 1, 2, 3, 4, 5 }) |length| {
            var short = value;
            short.blob = .{ .bytes = blob[0..length] };
            try expectWindows(zerde.json, Resumed, short, .{}, .{ .bytes = encoding });
        }
    }
    const cbor_value: ResumedCbor = .{
        .text = text.items,
        .blob = .{ .bytes = &blob },
        .raw = .{ .bytes = &.{ 0xa2, 0x61, 'a', 0x83, 1, 2, 3, 0x61, 'b', 0x61, 'x' } },
        .nested = &.{ &.{ .noop, .{ .delete = .{ .bytes = "gone" } } }, &.{}, &.{.noop} },
    };
    try expectWindows(zerde.cbor, ResumedCbor, cbor_value, .{}, .{});
    try expectWindows(zerde.cbor, ResumedCbor, cbor_value, .{}, .{ .deterministic = true });
    // Text of every length around the 1, 2 and 4 byte heads of CBOR, in a window that holds only a head and a little.
    inline for (.{ 0, 23, 24, 255, 256, 3000 }) |length| {
        var sized = cbor_value;
        sized.text = text.items[0..length];
        try expectWindows(zerde.cbor, ResumedCbor, sized, .{}, .{});
    }
}

test "a resumable write refuses what the whole write refuses, before the byte it concerns, and needs a window of one token" {
    const bad: Resumed = .{ .text = "a\xff", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "1" }, .numbers = &.{} };
    const Json = zerde.resumable.Writer(zerde.json, Resumed, .{}, .{});
    var window: [256]u8 = undefined;
    var resumed = Json.init();
    try std.testing.expectError(error.InvalidUtf8, resumed.fill(bad, &window));
    const bad_raw: Resumed = .{ .text = "a", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "{" }, .numbers = &.{} };
    var again = Json.init();
    try std.testing.expectError(error.UnexpectedToken, again.fill(bad_raw, &window));
    // A window smaller than one token is an error and not an endless loop.
    var small: [Json.min_window - 1]u8 = undefined;
    var tiny = Json.init();
    try std.testing.expectError(error.WindowTooSmall, tiny.fill(.{ .text = "a", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "1" }, .numbers = &.{} }, &small));
    // The minimum window is the largest token: a field name of the longest key, escaped.
    try std.testing.expect(Json.min_window >= zerde.typed.atomic_room + 6 * "numbers".len);
    const Longer = struct { a_name_that_is_a_good_deal_longer: u8 };
    try std.testing.expect(zerde.resumable.Writer(zerde.json, Longer, .{}, .{}).min_window > Json.min_window);
    // Bad CBOR text, and a Raw that is not deterministic in a deterministic write.
    const BadCbor = struct { s: []const u8, r: zerde.cbor.Raw };
    var cbor_window: [128]u8 = undefined;
    var bad_text = zerde.resumable.Writer(zerde.cbor, BadCbor, .{}, .{}).init();
    try std.testing.expectError(error.InvalidUtf8, bad_text.fill(.{ .s = "\xff", .r = .{ .bytes = &.{0x01} } }, &cbor_window));
    var bad_raw_cbor = zerde.resumable.Writer(zerde.cbor, BadCbor, .{}, .{ .deterministic = true }).init();
    try std.testing.expectError(error.NonDeterministicEncoding, bad_raw_cbor.fill(.{ .s = "a", .r = .{ .bytes = &.{ 0xbf, 0xff } } }, &cbor_window));
}

test "the pieces stop at the edge of a window exactly: a closing quote, a base64 tail, a CBOR head, a 40 digit number" {
    // JSON text that fills the window to its last byte: the closing quote waits for the next window.
    var small: [10]u8 = undefined;
    var w = std.Io.Writer.fixed(&small);
    var state: zerde.typed.TextState = .{};
    try std.testing.expectError(error.WindowFull, zerde.json.writeEscapedPart(&w, "abcdefghi", &state, false));
    try std.testing.expectEqual(@as(usize, 10), w.end);
    var next: [4]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&next);
    try zerde.json.writeEscapedPart(&w2, "abcdefghi", &state, false);
    try std.testing.expectEqualStrings("\"", w2.buffered());
    // A base64 tail of one byte needs four characters, and two are left: it waits.
    var tiny: [3]u8 = undefined;
    var wt = std.Io.Writer.fixed(&tiny);
    var bstate: zerde.typed.TextState = .{};
    try std.testing.expectError(error.WindowFull, zerde.json.writeBytesPart(&wt, .base64, "a", &bstate, false));
    try std.testing.expectEqualStrings("\"", wt.buffered());
    var rest: [8]u8 = undefined;
    var wr = std.Io.Writer.fixed(&rest);
    try zerde.json.writeBytesPart(&wr, .base64, "a", &bstate, false);
    try std.testing.expectEqualStrings("YQ==\"", wr.buffered());
    // A CBOR head of three bytes with two left writes nothing.
    var two: [2]u8 = undefined;
    var wc = std.Io.Writer.fixed(&two);
    var cbor_serializer = zerde.cbor.serializer(&wc, .{});
    var cstate: zerde.typed.TextState = .{};
    const long: [300]u8 = @splat('x');
    try std.testing.expectError(error.WindowFull, cbor_serializer.emitStringPart(&long, &cstate));
    try std.testing.expectEqual(@as(usize, 0), wc.end);
    try std.testing.expect(!cstate.started);
    // The widest numbers, in every window: i128's minimum is 40 characters and the widest f64 is 24.
    const Wide = struct { a: i128, b: f64, c: u128 };
    try expectWindows(zerde.json, Wide, .{ .a = std.math.minInt(i128), .b = -1.7976931348623157e308, .c = std.math.maxInt(u128) }, .{}, .{});
    try expectWindows(zerde.cbor, Wide, .{ .a = std.math.minInt(i64), .b = -1.7976931348623157e308, .c = std.math.maxInt(u64) }, .{}, .{});
}

test "a resumable write keeps 128 open containers, and refuses a deeper value instead of overrunning" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Each level of nesting is two containers: the one-entry map of a union and its array.
    var tree: RecTree = .{ .leaf = 1 };
    var window: [4096]u8 = undefined;
    for (0..70) |level| {
        const children = try arena.allocator().alloc(RecTree, 1);
        children[0] = tree;
        tree = .{ .node = children };
        const Cbor = zerde.resumable.Writer(zerde.cbor, RecTree, .{}, .{ .deterministic = true });
        var resumed = Cbor.init();
        if (level < 63) {
            const filled = try resumed.fill(tree, &window);
            try std.testing.expect(filled.done);
        } else if (level >= 64) {
            try std.testing.expectError(error.ResumeTooDeep, resumed.fill(tree, &window));
        }
    }
}

// ---- max_container_bytes, the bound of what an event-fed writer buffers --------------------------------------------

/// `{"a": text, "b": [1, 2, 3], "c": {"d": true}, "e": text as bytes}` as events into a value writer of `Format` with `cfg`; the output length.
fn scriptedMap(comptime Format: type, limit: usize, text: []const u8, allocator_in: std.mem.Allocator) !usize {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = Format.valueWriter(allocator_in, &out.writer, .{});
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
    var w = zerde.json.valueWriter(allocator, &out.writer, .{ .bytes = zerde.json.BytesEncoding.base64, .max_container_bytes = 40 });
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

// ---- gather encode, a skeleton and references -----------------------------------------------------------------------

const GatherFrame = struct {
    id: [4]u8,
    key: zerde.ByteString,
    payload: zerde.ByteString,
    meta: zerde.cbor.Raw,
    note: ?zerde.ByteString = null,
    name: []const u8,
    pub const serde = .{ .fields = .{ .note = .{ .optional = .absent } } };
};

test "a gather encode is the skeleton and references that assemble to the bytes of the whole write" {
    // The bytes the frame holds are in one region that the references are relative to.
    var heap: [4096]u8 align(16) = undefined;
    for (&heap, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const meta = [_]u8{ 0xa1, 0x61, 'k', 0x01 };
    @memcpy(heap[3000..][0..meta.len], &meta);
    const frame: GatherFrame = .{
        .id = .{ 1, 2, 3, 4 },
        .key = .{ .bytes = heap[100..108] },
        .payload = .{ .bytes = heap[1000..2500] },
        .meta = .{ .bytes = heap[3000..][0..meta.len] },
        .note = .{ .bytes = heap[200..204] },
        .name = "frame",
    };
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try zerde.serializeWith(zerde.cbor, &whole.writer, frame, .{}, .{ .deterministic = true });

    var skeleton: [256]u8 = undefined;
    var refs: [8]zerde.gather.Ref = undefined;
    const base = @intFromPtr(&heap);
    const gathered = try zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 1, frame, .{}, .{ .deterministic = true });
    // Four byte strings and the raw item are left out; the array `id` and the text are in the skeleton.
    try std.testing.expectEqual(@as(usize, 4), gathered.refs.len);
    try std.testing.expectEqual(whole.written().len, gathered.len());
    try std.testing.expect(gathered.skeleton.len < 64);
    // The references are in output order, at the offsets of the bytes in the region and of the gaps in the skeleton.
    try std.testing.expectEqual(@as(u32, 100), gathered.refs[0].offset);
    try std.testing.expectEqual(@as(u32, 8), gathered.refs[0].len);
    // In key order: key, meta (the raw item), note, payload.
    try std.testing.expectEqual(@as(u32, 3000), gathered.refs[1].offset);
    try std.testing.expectEqual(@as(u32, 200), gathered.refs[2].offset);
    try std.testing.expectEqual(@as(u32, 1000), gathered.refs[3].offset);
    try std.testing.expectEqual(@as(u32, 1500), gathered.refs[3].len);
    for (gathered.refs[1..], gathered.refs[0 .. gathered.refs.len - 1]) |next, before| try std.testing.expect(next.skeleton_offset >= before.skeleton_offset);
    var out: [2048]u8 = undefined;
    const mem: wire.Memory = .{ .base = base, .regions = &.{&heap} };
    try std.testing.expectEqualSlices(u8, whole.written(), try zerde.gather.assemble(&out, gathered, mem));

    // Only the byte strings of at least min_len are left out: here the payload and nothing else.
    var skeleton_small: [256]u8 = undefined;
    var refs_small: [8]zerde.gather.Ref = undefined;
    const big = try zerde.gather.encode(GatherFrame, &skeleton_small, &refs_small, base, 100, frame, .{}, .{ .deterministic = true });
    try std.testing.expectEqual(@as(usize, 1), big.refs.len);
    try std.testing.expectEqualSlices(u8, whole.written(), try zerde.gather.assemble(&out, big, mem));
    // None at all: the skeleton is the whole frame.
    var skeleton_all: [2048]u8 = undefined;
    const none = try zerde.gather.encode(GatherFrame, &skeleton_all, &refs_small, base, 100_000, frame, .{}, .{ .deterministic = true });
    try std.testing.expectEqual(@as(usize, 0), none.refs.len);
    try std.testing.expectEqualSlices(u8, whole.written(), none.skeleton);
}

test "a gather encode refuses a short skeleton or list, bytes below its base, and a reference outside the memory" {
    var heap: [512]u8 align(16) = @splat(7);
    const frame: GatherFrame = .{ .id = .{ 0, 0, 0, 0 }, .key = .{ .bytes = heap[10..20] }, .payload = .{ .bytes = heap[100..300] }, .meta = .{ .bytes = &.{0xa0} }, .name = "n" };
    var skeleton: [256]u8 = undefined;
    var refs: [8]zerde.gather.Ref = undefined;
    const base = @intFromPtr(&heap);
    // The raw item is a literal outside the heap, so with a floor of one byte it is below `base` or beyond a u32.
    const outside = zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 1, frame, .{}, .{});
    try std.testing.expectError(error.OffsetOutOfRange, outside);
    // With a floor above its length the raw item stays in the skeleton, and the rest is inside the heap.
    const ok = try zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 2, frame, .{}, .{});
    try std.testing.expectEqual(@as(usize, 2), ok.refs.len);
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.encode(GatherFrame, &skeleton, refs[0..1], base, 2, frame, .{}, .{}));
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.encode(GatherFrame, skeleton[0..10], &refs, base, 2, frame, .{}, .{}));
    // The whole frame needs room, and each reference must name memory the caller says it holds.
    var small: [10]u8 = undefined;
    const mem: wire.Memory = .{ .base = base, .regions = &.{&heap} };
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.assemble(&small, ok, mem));
    var out: [1024]u8 = undefined;
    const elsewhere: wire.Memory = .{ .base = base, .regions = &.{heap[0..50]} };
    try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.assemble(&out, ok, elsewhere));
    // An offset that does not fit 32 bits is refused and not cut: with a base of zero the heap is far above 4 GiB on a 64-bit target.
    if (@sizeOf(usize) > 4) try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.encode(GatherFrame, &skeleton, &refs, 0, 2, frame, .{}, .{}));
    // Bytes below the base are refused as they are written.
    try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.encode(GatherFrame, &skeleton, &refs, base + 100, 2, frame, .{}, .{}));
}

// ---- an integral JSON number into an integer, by its exact decimal value ------------------------------------------

fn expectIntegral(comptime T: type, expected: T, text: []const u8) !void {
    const got = try zerde.json.parseSliceWith(T, allocator, text, .{}, .{});
    try std.testing.expectEqual(expected, got);
}

fn expectIntegralError(comptime T: type, expected: anyerror, text: []const u8) !void {
    try std.testing.expectError(expected, zerde.json.parseSliceWith(T, allocator, text, .{}, .{}));
}

/// `head`, `zeros` zeros, `tail` as one number text, read into an `i64`: its value, or the error it is refused with.
fn expectIntegralPadded(expected: anytype, head: []const u8, zeros: usize, tail: []const u8) !void {
    const text = try allocator.alloc(u8, head.len + zeros + tail.len);
    defer allocator.free(text);
    @memcpy(text[0..head.len], head);
    @memset(text[head.len..][0..zeros], '0');
    @memcpy(text[head.len + zeros ..], tail);
    const result = zerde.json.parseSliceWith(i64, allocator, text, .{}, .{});
    if (@typeInfo(@TypeOf(expected)) == .error_set) {
        try std.testing.expectError(expected, result);
    } else {
        try std.testing.expectEqual(@as(i64, expected), try result);
    }
}

test "a JSON integer field takes a number whose exact decimal value is an integer, whatever its spelling" {
    try expectIntegral(i64, 1, "1.0");
    try expectIntegral(i64, 100, "1e2");
    try expectIntegral(i64, 100, "1E+2");
    try expectIntegral(i64, 100, "1.00e2");
    try expectIntegral(i64, 1, "10e-1");
    try expectIntegral(i64, 5, "0.5e1");
    try expectIntegral(i64, 15, "1.50e1");
    try expectIntegral(i64, 123, "12300e-2");
    try expectIntegral(i64, -42, "-4.2e1");
    try expectIntegral(i64, 0, "0.0");
    try expectIntegral(i64, 0, "-0.0");
    try expectIntegral(i64, 0, "0e5");
    try expectIntegral(i64, 0, "0e999999999999");
    try expectIntegral(i64, 7, "7.000000000000000000000000000000000000000000000");
    try expectIntegral(i64, 70, "7.000000000000000000000000000000000000000000000e1");
    // Integers still read as before.
    try expectIntegral(i64, 12, "12");
    try expectIntegral(u8, 255, "255.0");
    try expectIntegral(u8, 0, "-0e0");
    // `-0` is the number zero, which an unsigned type holds: spelled as an integer or as a float it is read alike.
    try expectIntegral(u8, 0, "-0");
    try expectIntegral(u8, 0, "-0.0");
    // More digits than a binary64 holds are exact: these are not rounded.
    try expectIntegral(u128, 100000000000000000000, "100000000000000000000.0");
    try expectIntegral(i128, std.math.maxInt(i128), "170141183460469231731687303715884105727.0");
    try expectIntegral(i128, std.math.maxInt(i128), "1.70141183460469231731687303715884105727e38");
    try expectIntegral(i128, std.math.minInt(i128), "-170141183460469231731687303715884105728e0");
    try expectIntegral(u128, std.math.maxInt(u128), "340282366920938463463374607431768211455.0");
    try expectIntegral(i64, 9007199254740993, "9007199254740993.0");
    try expectIntegral(i64, 9007199254740993, "9.007199254740993e15");
}

test "a JSON integer field refuses a value that has a fraction, or does not fit, by its digits and not its binary64 value" {
    try expectIntegralError(i64, error.UnexpectedType, "1.5");
    try expectIntegralError(i64, error.UnexpectedType, "1.0000000000000001");
    try expectIntegralError(i64, error.UnexpectedType, "1e-1");
    try expectIntegralError(i64, error.UnexpectedType, "100e-3");
    try expectIntegralError(i64, error.UnexpectedType, "1e-999999999999");
    try expectIntegralError(i64, error.UnexpectedType, "9007199254740993.5");
    // A nonzero digit far out after the point is a fraction even where a double would round it away.
    try expectIntegralError(i64, error.UnexpectedType, "1.000000000000000000000000000000000000000000000000000001");
    try expectIntegralError(u8, error.IntegerOverflow, "256.0");
    try expectIntegralError(u8, error.IntegerOverflow, "-1.0");
    try expectIntegralError(u8, error.IntegerOverflow, "2.56e2");
    try expectIntegralError(i8, error.IntegerOverflow, "128.0");
    try expectIntegralError(i8, error.IntegerOverflow, "-129.0");
    try expectIntegralError(i64, error.IntegerOverflow, "1e999999999999");
    try expectIntegralError(i64, error.IntegerOverflow, "1e99999999999999999999999999");
    try expectIntegralError(i64, error.UnexpectedType, "1e-99999999999999999999999999");
    try expectIntegral(i64, 0, "0e99999999999999999999999999");
    try expectIntegralError(i64, error.IntegerOverflow, "1e40");
    try expectIntegralError(i128, error.IntegerOverflow, "170141183460469231731687303715884105728.0");
    try expectIntegralError(u128, error.IntegerOverflow, "340282366920938463463374607431768211456.0");
    try expectIntegralError(i128, error.IntegerOverflow, "1" ++ comptime longName(60, '0') ++ ".0");
    // A fraction of a million digits cancels no exponent: the scale is the true one, in sign and size.
    try expectIntegralPadded(error.IntegerOverflow, "0.", 999_999, "1e2000000");
    try expectIntegralPadded(error.UnexpectedType, "1", 1_500_000, "e-2000000");
    try expectIntegralPadded(1, "0.", 999_999, "1e1000000");
    // Something that is not an integer type, a string, a bad number.
    try expectIntegralError(i64, error.InvalidNumber, "\"1.0\"");
    try expectIntegralError(i64, error.InvalidNumber, "1.");
}

test "negative zero is the number zero for an unsigned integer, and any other negative is out of range" {
    // RFC 8259 writes `-0` as a number, whose value is zero; zero is in range for `u8`, as `-0.0` is.
    const zero = try zerde.json.parseSlice(u8, allocator, "-0");
    try std.testing.expectEqual(@as(u8, 0), zero);
    try expectJsonError(u8, error.IntegerOverflow, "-1");
    try expectJsonError(u8, error.IntegerOverflow, "-256");
    try std.testing.expectEqual(@as(u8, 0), try zerde.json.parseSlice(u8, allocator, "-0.0"));
}

test "a JSON integer field takes a whole number inside a struct, with the typed layer's bounds unchanged" {
    const Fields = struct {
        count: u16,
        steps: []const i32,
        ratio: f64,
        maybe: ?u8 = null,
        pub const serde = .{ .fields = .{ .count = .{ .max = 100 }, .maybe = .{ .optional = .absent } } };
    };
    const got = try zerde.json.parseSliceWith(Fields, allocator, "{\"count\": 1e2, \"steps\": [1.0, -2e0, 3.0e1], \"ratio\": 1e2, \"maybe\": 2.0e0}", .{}, .{});
    defer zerde.free(allocator, got);
    try std.testing.expectEqual(@as(u16, 100), got.count);
    try std.testing.expectEqualSlices(i32, &.{ 1, -2, 30 }, got.steps);
    try std.testing.expectEqual(@as(f64, 100), got.ratio);
    try std.testing.expectEqual(@as(?u8, 2), got.maybe);
    // The field's own bound applies to the value read, and a missing exact value is not made up.
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSliceWith(Fields, allocator, "{\"count\": 1.01e2, \"steps\": [], \"ratio\": 0}", .{}, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.json.parseSliceWith(Fields, allocator, "{\"count\": 1.5, \"steps\": [], \"ratio\": 0}", .{}, .{}));
    // Through a decode into the wire layout, as the config of a request.
    var region: Region = .{};
    const input = "{\"count\":1e1,\"steps\":[2.0],\"ratio\":1}";
    @memcpy(region.bytes[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const w = try wire.decode(zerde.json, Fields, &arena, region.base(), region.bytes[0..input.len], .{}, .{ .max_items = 16, .max_string_len = 16 });
    try std.testing.expectEqual(@as(u16, 10), w.count);
}

// ---- ZON: a whole float literal into an integer, decided on the text of the literal --------------------------------

fn zonField(comptime T: type, literal: []const u8) !T {
    const Box = struct { x: T };
    const source = try std.fmt.allocPrint(allocator, ".{{ .x = {s} }}", .{literal});
    defer allocator.free(source);
    const box = try zerde.parseSlice(zerde.zon, Box, allocator, source);
    return box.x;
}

fn expectZonField(comptime T: type, expected: T, literal: []const u8) !void {
    try std.testing.expectEqual(expected, try zonField(T, literal));
}

fn expectZonFieldError(comptime T: type, expected: anyerror, literal: []const u8) !void {
    try std.testing.expectError(expected, zonField(T, literal));
}

test "a ZON integer field takes a whole float literal, decided on its text" {
    try expectZonField(i64, 2, "2.0");
    try expectZonField(u8, 100, "1e2");
    try expectZonField(i64, 123, "12300e-2");
    try expectZonField(u8, 0, "-0.0");
    try expectZonField(i64, -2, "-2.0");
    try expectZonField(i64, 1000, "1_000.0");
    // An underscore in the fraction is not a fraction digit.
    try expectZonField(u8, 2, "2.0_0");
    try expectZonField(i64, -100, "-1e2");
    try expectZonField(i64, 10000000000, "1e1_0");
    try expectZonField(i64, 12, "12");
    // More digits than a binary64, or a binary128, holds are exact.
    try expectZonField(i64, 9007199254740993, "9007199254740993.0");
    try expectZonField(i64, -9007199254740993, "-9007199254740993.0");
    try expectZonField(u64, std.math.maxInt(u64), "18446744073709551615.0");
    try expectZonField(u128, std.math.maxInt(u128), "340282366920938463463374607431768211455.0");
    try expectZonField(i128, std.math.minInt(i128), "-170141183460469231731687303715884105728.0");
    try expectZonFieldError(i128, error.UnexpectedType, "1.0000000000000000000000000000000000000001");
    try expectZonFieldError(i64, error.UnexpectedType, "1.0000000000000001");
    try expectZonFieldError(i64, error.UnexpectedType, "2.5");
    try expectZonFieldError(i64, error.UnexpectedType, "1e-1");
}

test "a ZON integer field refuses a float literal out of range, with no panic" {
    try expectZonFieldError(i64, error.IntegerOverflow, "1e100");
    try expectZonFieldError(u8, error.IntegerOverflow, "256.0");
    try expectZonFieldError(u8, error.IntegerOverflow, "-1.0");
    try expectZonFieldError(u64, error.IntegerOverflow, "18446744073709551616.0");
    try expectZonFieldError(i64, error.IntegerOverflow, "1e999999999999");
    try expectZonFieldError(i64, error.IntegerOverflow, "-1e100");
}

test "a ZON integer field decides a hex float literal from its text, in base 2" {
    try expectZonField(u8, 16, "0x1p4");
    try expectZonField(u8, 12, "0x1.8p3");
    try expectZonField(i64, -16, "-0x1p4");
    try expectZonField(u64, 0x1000, "0x1_0p8");
    try expectZonField(u8, 0, "0x0.0p4");
    try expectZonFieldError(u8, error.UnexpectedType, "0x1.8p0");
    try expectZonFieldError(u8, error.UnexpectedType, "0x1p-1");
    try expectZonFieldError(u128, error.IntegerOverflow, "0x1p200");
    try expectZonFieldError(u8, error.IntegerOverflow, "0x1p8");
    // A mantissa of more than 113 significant bits is not rounded: one set bit worth 2^-4 is a fraction, and the same
    // mantissa shifted up is whole.
    try expectZonFieldError(u128, error.UnexpectedType, "0x1.000000000000000000000000000001p116");
    try expectZonField(u128, (1 << 124) + (1 << 4), "0x1.000000000000000000000000000001p124");
    try expectZonField(i8, -128, "-0x1p7");
    try expectZonFieldError(i8, error.IntegerOverflow, "0x1p7");
}

test "a ZON integer field of one or two bits reads, whole float literals included" {
    try expectZonField(u1, 1, "1");
    try expectZonField(u1, 1, "1.0");
    try expectZonField(u1, 1, "0x1p0");
    try expectZonField(i2, -1, "-1");
    try expectZonField(i2, -2, "-0x1p1");
    try expectZonField(i2, 1, "1e0");
    try expectZonFieldError(u1, error.IntegerOverflow, "2.0");
    try expectZonFieldError(u1, error.IntegerOverflow, "0x1p1");
    try expectZonFieldError(i2, error.IntegerOverflow, "2.0");
    try expectZonFieldError(i2, error.IntegerOverflow, "-0x1.8p1");
    try expectZonFieldError(u1, error.UnexpectedType, "0.5");
}

test "a ZON float field refuses a literal out of its range, as JSON does" {
    // Beyond even f128's range: an infinite literal is a number too large, and `inf` is the identifier.
    try expectZonFieldError(f64, error.FloatOutOfRange, "1e5000");
    try expectZonFieldError(f64, error.FloatOutOfRange, "-1e5000");
    try expectZonFieldError(f128, error.FloatOutOfRange, "1e5000");
    try expectZonFieldError(f64, error.FloatOutOfRange, "1e999");
    try expectZonFieldError(f64, error.FloatOutOfRange, "-1e999");
    try expectZonFieldError(f32, error.FloatOutOfRange, "1e50");
    try expectZonFieldError(f64, error.FloatOutOfRange, "1" ++ comptime longName(400, '0'));
    try expectZonFieldError(f16, error.FloatOutOfRange, "100000");
    try expectZonField(f64, 1e300, "1e300");
    try expectZonField(f32, 2.5, "2.5");
    try expectZonField(f64, std.math.inf(f64), "inf");
    try expectZonField(f64, -std.math.inf(f64), "-inf");
}

// ---- TOML numbers, YAML numbers, and floats written so that they read back -------------------------------------------------

const FloatBox = struct { a: f64 };
const FloatList = struct { a: []const f64 };

fn expectSameFloat(expected: f64, actual: f64) !void {
    if (std.math.isNan(expected)) return std.testing.expect(std.math.isNan(actual));
    try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(actual)));
}

const written_floats = [_]f64{ 2.0, 1e20, 1e39, 1e300, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), -0.0, 5e-324, 1.5, -2.0 };

test "a float written to TOML or YAML reads back as a float of the same value" {
    inline for (.{ zerde.toml, zerde.yaml }) |Format| {
        for (written_floats) |value| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.serialize(Format, &out.writer, FloatBox{ .a = value });
            const back = try zerde.parseSlice(Format, FloatBox, allocator, out.written());
            try expectSameFloat(value, back.a);
        }
        const list = FloatList{ .a = &written_floats };
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, list);
        const back = try zerde.parseSlice(Format, FloatList, allocator, out.written());
        defer allocator.free(back.a);
        try std.testing.expectEqual(written_floats.len, back.a.len);
        for (written_floats, back.a) |want, got| try expectSameFloat(want, got);
    }
}

test "TOML and YAML write a float with a point or an exponent, and their own words for infinity and NaN" {
    inline for (.{
        .{ 2.0, "a = 2.0\n", "a: 2.0" },
        .{ 1e20, "a = 100000000000000000000.0\n", "a: 100000000000000000000.0" },
        .{ 1e39, "a = 1e+39\n", "a: 1e+39" },
        .{ 1e300, "a = 1e+300\n", "a: 1e+300" },
        .{ -0.0, "a = -0.0\n", "a: -0.0" },
        .{ 1.5, "a = 1.5\n", "a: 1.5" },
        .{ std.math.inf(f64), "a = inf\n", "a: .inf" },
        .{ -std.math.inf(f64), "a = -inf\n", "a: -.inf" },
        .{ std.math.nan(f64), "a = nan\n", "a: .nan" },
    }) |case| {
        const value: f64 = case[0];
        var toml_out: std.Io.Writer.Allocating = .init(allocator);
        defer toml_out.deinit();
        try zerde.serialize(zerde.toml, &toml_out.writer, FloatBox{ .a = value });
        try std.testing.expectEqualStrings(case[1], toml_out.written());
        var yaml_out: std.Io.Writer.Allocating = .init(allocator);
        defer yaml_out.deinit();
        try zerde.serialize(zerde.yaml, &yaml_out.writer, FloatBox{ .a = value });
        try std.testing.expectEqualStrings(case[2], yaml_out.written());
    }
}

test "a dynamic Value of floats is written to TOML and YAML so that it reads back" {
    // A CBOR map of one float: 2.0, 1e39, 1e300, infinity, -infinity and NaN, each as a double.
    const wants = [_]f64{ 2.0, 1e39, 1e300, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };
    for (wants) |want| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'a', 0xfb });
        var bits: [8]u8 = undefined;
        std.mem.writeInt(u64, &bits, @bitCast(want), .big);
        try input.appendSlice(allocator, &bits);
        var value = try zerde.value.parseSlice(zerde.cbor, allocator, input.items);
        defer value.deinit(allocator);
        inline for (.{ zerde.toml, zerde.yaml }) |Format| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.value.serialize(Format, &out.writer, value);
            const back = try zerde.parseSlice(Format, FloatBox, allocator, out.written());
            try expectSameFloat(want, back.a);
        }
    }
}

const NumberDoc = struct { a: i64, b: f64, c: f64, d: f64, e: u32, f: f64, g: f64, h: f64, i: f64, j: f64, k: u32, l: u8, m: u8 };

test "TOML reads every number of the TOML 1.0 grammar" {
    const doc =
        \\a = 1_000
        \\b = 1_000.5
        \\c = 1e1_0
        \\d = 1e06
        \\e = 0x0001
        \\f = inf
        \\g = +inf
        \\h = -inf
        \\i = nan
        \\j = -nan
        \\k = 0xDEAD_BEEF
        \\l = 0o17
        \\m = 0b1010
        \\
    ;
    const got = try zerde.parseSlice(zerde.toml, NumberDoc, allocator, doc);
    try std.testing.expectEqual(@as(i64, 1000), got.a);
    try std.testing.expectEqual(@as(f64, 1000.5), got.b);
    try std.testing.expectEqual(@as(f64, 1e10), got.c);
    try std.testing.expectEqual(@as(f64, 1e6), got.d);
    try std.testing.expectEqual(@as(u32, 1), got.e);
    try std.testing.expectEqual(std.math.inf(f64), got.f);
    try std.testing.expectEqual(std.math.inf(f64), got.g);
    try std.testing.expectEqual(-std.math.inf(f64), got.h);
    try std.testing.expect(std.math.isNan(got.i) and std.math.isNan(got.j));
    // The sign of `nan` is read: `-nan` has the sign bit.
    try std.testing.expect(!std.math.signbit(got.i) and std.math.signbit(got.j));
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), got.k);
    try std.testing.expectEqual(@as(u8, 15), got.l);
    try std.testing.expectEqual(@as(u8, 10), got.m);
    try std.testing.expectEqual(@as(i64, -1000), (try zerde.parseSlice(zerde.toml, struct { x: i64 }, allocator, "x = -1_000\n")).x);
    try std.testing.expectEqual(@as(i64, 7), (try zerde.parseSlice(zerde.toml, struct { x: i64 }, allocator, "x = +7\n")).x);
}

fn expectTomlNumberError(expected: anyerror, text: []const u8) !void {
    const source = try std.fmt.allocPrint(allocator, "x = {s}\n", .{text});
    defer allocator.free(source);
    try std.testing.expectError(expected, zerde.parseSlice(zerde.toml, struct { x: f64 }, allocator, source));
}

test "TOML refuses a number that the TOML 1.0 grammar does not allow" {
    // An underscore stands between two digits only.
    for ([_][]const u8{ "1__0", "1_", "1_.5", "1._5", "0x_1", "1e_1", "1e1_", "0x1_", "0b1__0", "1_e1" }) |text| try expectTomlNumberError(error.InvalidNumber, text);
    try expectTomlNumberError(error.UnexpectedToken, "_1");
    // No sign on a prefixed integer, no point without a digit after it, no leading zero in a decimal integer part.
    try expectTomlNumberError(error.InvalidNumber, "+0x1");
    try expectTomlNumberError(error.InvalidNumber, "-0b1");
    try expectTomlNumberError(error.InvalidNumber, "1.");
    try expectTomlNumberError(error.InvalidNumber, "1.e5");
    try expectTomlNumberError(error.InvalidNumber, "1e");
    try expectTomlNumberError(error.UnexpectedToken, ".5");
    try expectTomlNumberError(error.TrailingCharacters, "0123");
    try expectTomlNumberError(error.TrailingCharacters, "00.5");
    try expectTomlNumberError(error.TrailingCharacters, "0X1");
    try expectTomlNumberError(error.TrailingCharacters, "infinity2");
    try expectTomlNumberError(error.UnexpectedToken, "Inf");
    try expectTomlNumberError(error.InvalidNumber, "0o8");
    try expectTomlNumberError(error.InvalidNumber, "0b2");
    // An integer beyond 128 bits is not a number this reader holds.
    try expectTomlNumberError(error.InvalidNumber, "1_" ++ comptime longName(60, '0'));
    try expectTomlNumberError(error.InvalidNumber, "0x1" ++ comptime longName(40, '0'));
    // A TOML integer field refuses a float, as every self-describing format but JSON does.
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.toml, struct { x: u8 }, allocator, "x = 2.0\n"));
}

test "TOML reads a float of any length, with underscores or without" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "x = 1.");
    for (0..80) |_| try text.appendSlice(allocator, "0_0");
    try text.appendSlice(allocator, "1\n");
    const got = try zerde.parseSlice(zerde.toml, struct { x: f64 }, allocator, text.items);
    try std.testing.expectEqual(@as(f64, 1.0), got.x);
    // The same digits without any `_` are read in place.
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(allocator);
    try plain.appendSlice(allocator, "x = 1.");
    for (0..160) |_| try plain.append(allocator, '0');
    try plain.appendSlice(allocator, "1\n");
    try std.testing.expectEqual(@as(f64, 1.0), (try zerde.parseSlice(zerde.toml, struct { x: f64 }, allocator, plain.items)).x);
}

test "YAML reads .inf and .nan as floats, a hex integer with an E as an integer, and refuses an overflowing float" {
    const Doc = struct { x: f64 };
    for ([_][]const u8{ ".inf", ".Inf", ".INF", "+.inf", "+.Inf", "+.INF" }) |text| {
        const source = try std.fmt.allocPrint(allocator, "x: {s}\n", .{text});
        defer allocator.free(source);
        try std.testing.expectEqual(std.math.inf(f64), (try zerde.parseSlice(zerde.yaml, Doc, allocator, source)).x);
    }
    for ([_][]const u8{ "-.inf", "-.Inf", "-.INF" }) |text| {
        const source = try std.fmt.allocPrint(allocator, "x: {s}\n", .{text});
        defer allocator.free(source);
        try std.testing.expectEqual(-std.math.inf(f64), (try zerde.parseSlice(zerde.yaml, Doc, allocator, source)).x);
    }
    for ([_][]const u8{ ".nan", ".NaN", ".NAN" }) |text| {
        const source = try std.fmt.allocPrint(allocator, "x: {s}\n", .{text});
        defer allocator.free(source);
        try std.testing.expect(std.math.isNan((try zerde.parseSlice(zerde.yaml, Doc, allocator, source)).x));
    }
    try std.testing.expectEqual(std.math.inf(f32), (try zerde.parseSlice(zerde.yaml, struct { x: f32 }, allocator, "x: .inf\n")).x);
    // Other words stay strings, and an integer field refuses a float word.
    for ([_][]const u8{ ".infx", "inf", "+.nan", "nan", ".inf.", "..inf" }) |word| {
        const source = try std.fmt.allocPrint(allocator, "x: {s}\n", .{word});
        defer allocator.free(source);
        const text = try zerde.parseSlice(zerde.yaml, struct { x: []const u8 }, allocator, source);
        defer allocator.free(text.x);
        try std.testing.expectEqualStrings(word, text.x);
    }
    // The writer quotes them, since other parsers take them for floats.
    for ([_][]const u8{ "inf", "NaN", "Infinity" }) |word| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, .{ .x = word });
        try std.testing.expectEqual('"', out.written()["x: ".len]);
    }
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, struct { x: i64 }, allocator, "x: .inf\n"));
    // A hex integer has digits `e` and `E`, which do not make it a float.
    try std.testing.expectEqual(@as(u8, 30), (try zerde.parseSlice(zerde.yaml, struct { x: u8 }, allocator, "x: 0x1E\n")).x);
    try std.testing.expectEqual(@as(u8, 14), (try zerde.parseSlice(zerde.yaml, struct { x: u8 }, allocator, "x: 0xe\n")).x);
    try std.testing.expectEqual(@as(u64, 0xFFFFFFFFFFFFFFFE), (try zerde.parseSlice(zerde.yaml, struct { x: u64 }, allocator, "x: 0xFFFFFFFFFFFFFFFE\n")).x);
    try std.testing.expectEqual(@as(i64, -30), (try zerde.parseSlice(zerde.yaml, struct { x: i64 }, allocator, "x: -0x1E\n")).x);
    // YAML has no hex float: it is text.
    for ([_][]const u8{ "x: 0x1.8\n", "x: 0x1.8p3\n", "x: 0x1Fa1.5\n" }) |source| {
        try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, Doc, allocator, source));
        const text = try zerde.parseSlice(zerde.yaml, struct { x: []const u8 }, allocator, source);
        defer zerde.free(allocator, text);
        try std.testing.expectEqualStrings(source[3 .. source.len - 1], text.x);
    }
    // A number too large for its float field is not infinity.
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.yaml, Doc, allocator, "x: 1e999\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.yaml, Doc, allocator, "x: -1e999\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.yaml, struct { x: f32 }, allocator, "x: 1e50\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.yaml, struct { x: i64 }, allocator, "x: 1e999\n"));
    // A field that is skipped is not read as a float.
    try std.testing.expectEqual(@as(f64, 1.5), (try zerde.parseSlice(zerde.yaml, Doc, allocator, "y: 1e999\nx: 1.5\n")).x);
}

test "TOML refuses a float too large for its field, and takes an inf literal" {
    const Doc = struct { x: f64 };
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, Doc, allocator, "x = 1e999\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, Doc, allocator, "x = -1e999\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, struct { x: f32 }, allocator, "x = 1e50\n"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, struct { x: i64 }, allocator, "x = 1e999\n"));
    try std.testing.expectEqual(@as(f64, 1.5), (try zerde.parseSlice(zerde.toml, Doc, allocator, "y = 1e999\nx = 1.5\n")).x);
    try std.testing.expectEqual(@as(f64, 3), (try zerde.parseSlice(zerde.toml, Doc, allocator, "x = 3\n")).x);
}

test "a string that reads back as another kind of YAML scalar is written quoted" {
    const Doc = struct { s: []const u8 };
    const tricky = [_][]const u8{ ".inf", "+.inf", "-.inf", ".Inf", ".INF", ".nan", ".NaN", ".NAN", "0x1E", "0xe", "1e999", "2.0", "null", "true", "~", "yes", "12", "-3" };
    for (tricky) |text| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, Doc{ .s = text });
        try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), '"') != null);
        const back = try zerde.parseSlice(zerde.yaml, Doc, allocator, out.written());
        defer allocator.free(back.s);
        try std.testing.expectEqualStrings(text, back.s);
    }
    // A plain word is not quoted.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.yaml, &out.writer, Doc{ .s = "hello" });
    try std.testing.expectEqualStrings("s: hello", out.written());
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
    try std.testing.expectError(error.MissingField, zerde.cbor.parseSliceWith(Many, allocator, &input, .{}, .{ .mode = zerde.cbor.Mode.strict }));
    // Through the wire sink, whose arena is put back.
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    try std.testing.expectError(error.MissingField, wire.decode(zerde.cbor, Many, &arena, region.base(), region.bytes[0..input.len], .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 64, .max_string_len = 64 }));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    const ok = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x81, 0xa3, 0x00, 0x01, 0x01, 0x60, 0x04, 0x02 };
    @memcpy(region.bytes[0..ok.len], &ok);
    const decoded = try wire.decode(zerde.cbor, Many, &arena, region.base(), region.bytes[0..ok.len], .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 64, .max_string_len = 64 });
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

// ---- a sorted map, for keys that are data ---------------------------------------------------------------------

const Labels = zerde.SortedMap([]const u8);
const Limits = zerde.SortedMap(u32);
const Maps = struct {
    id: u8,
    labels: Labels,
    limits: Limits,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .labels = .{ .max_len = 4 }, .limits = .{ .max_len = 3, .elem = .{ .max = 100 } } } };
};

fn sampleMaps() Maps {
    const labels = [_]Labels.Entry{ .{ .key = "a", .value = "x" }, .{ .key = "b", .value = "yy" }, .{ .key = "cc", .value = "" }, .{ .key = "ab", .value = "z" } };
    const limits = [_]Limits.Entry{ .{ .key = "r", .value = 5 }, .{ .key = "w", .value = 100 } };
    // The labels array above is not in order (`ab` after `cc`): the caller of a test sorts what it needs.
    return .{ .id = 1, .labels = .{ .entries = labels[0..3] }, .limits = .{ .entries = &limits } };
}

test "a sorted map is found by binary search, over every key of a set, and says when it is not sorted" {
    var storage: [40]Limits.Entry = undefined;
    var keys: [40][3]u8 = undefined;
    // Keys of one to three bytes, in encoded-key order: shorter first, then bytewise.
    var count: usize = 0;
    for (1..4) |length| {
        var letter: u8 = 'a';
        while (letter < 'a' + 13 and count < 40) : (letter += 1) {
            keys[count] = .{ letter, 'z', letter + 1 };
            storage[count] = .{ .key = keys[count][0..length], .value = @intCast(count) };
            count += 1;
        }
    }
    const map: Limits = .{ .entries = storage[0..count] };
    try std.testing.expect(map.isSorted());
    for (storage[0..count], 0..) |entry, at| {
        try std.testing.expectEqual(@as(?usize, at), map.index(entry.key));
        try std.testing.expectEqual(@as(?u32, @intCast(at)), map.get(entry.key));
        try std.testing.expectEqual(@as(u32, @intCast(at)), map.getPtr(entry.key).?.*);
    }
    // Keys that are not there, before, between and after.
    for ([_][]const u8{ "", "0", "aa", "b!", "zzzz", "q", "az!" }) |absent| try std.testing.expectEqual(@as(?u32, null), map.get(absent));
    // Edges: empty, one, two.
    const none: Limits = .{ .entries = &.{} };
    try std.testing.expectEqual(@as(?u32, null), none.get("a"));
    try std.testing.expect(none.isSorted());
    try std.testing.expectEqual(@as(?u32, 1), (Limits{ .entries = &.{.{ .key = "a", .value = 1 }} }).get("a"));
    // Not sorted, and a repeat.
    try std.testing.expect(!(Limits{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 1 } } }).isSorted());
    try std.testing.expect(!(Limits{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 1 } } }).isSorted());
    // Length first: `b` before `aa`.
    try std.testing.expect((Limits{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "aa", .value = 1 } } }).isSorted());
}

test "a sorted map is written in key order, in both formats, and read back; what is not in order is refused both ways" {
    const value = sampleMaps();
    var cbor_out = try writeCbor(value, .{}, .{ .deterministic = true });
    defer cbor_out.deinit();
    // {"id": 1, "labels": {"a": "x", "b": "yy", "cc": ""}, "limits": {"r": 5, "w": 100}} in deterministic order.
    try std.testing.expectEqualSlices(u8, &.{
        0xa3, 0x62, 'i',  'd',  0x01,
        0x66, 'l',  'a',  'b',  'e',
        'l',  's',  0xa3, 0x61, 'a',
        0x61, 'x',  0x61, 'b',  0x62,
        'y',  'y',  0x62, 'c',  'c',
        0x60, 0x66, 'l',  'i',  'm',
        'i',  't',  's',  0xa2, 0x61,
        'r',  0x05, 0x61, 'w',  0x18,
        0x64,
    }, cbor_out.written());
    const back = try zerde.cbor.parseSliceWith(Maps, allocator, cbor_out.written(), .{}, strict);
    defer zerde.free(allocator, back);
    try std.testing.expectEqualStrings("yy", back.labels.get("b").?);
    try std.testing.expectEqual(@as(?u32, 100), back.limits.get("w"));
    try std.testing.expect(back.labels.isSorted());
    var json_out = try writeJson(value, .{}, .{});
    defer json_out.deinit();
    try std.testing.expectEqualStrings("{\"id\":1,\"labels\":{\"a\":\"x\",\"b\":\"yy\",\"cc\":\"\"},\"limits\":{\"r\":5,\"w\":100}}", json_out.written());
    const from_json = try zerde.json.parseSlice(Maps, allocator, json_out.written());
    defer zerde.free(allocator, from_json);
    try std.testing.expectEqualStrings("x", from_json.labels.get("a").?);
    // The default CBOR write, with indefinite maps, reads back too.
    var plain = try writeCbor(value, .{}, .{});
    defer plain.deinit();
    const again = try zerde.cbor.parseSlice(Maps, allocator, plain.written());
    defer zerde.free(allocator, again);
    try std.testing.expectEqual(@as(usize, 3), again.labels.entries.len);

    // A write refuses entries out of order, and a repeat, in every format, with the errors of a strict read.
    const unordered: Limits = .{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 2 } } };
    const repeated: Limits = .{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } } };
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &sink.writer, unordered, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.json, &sink.writer, unordered, .{}, .{}));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &sink.writer, repeated, .{}, .{}));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &sink.writer, repeated, .{}, .{}));
}

test "a sorted map read refuses a repeated key in every read, and an unsorted one only when strict; any other read sorts it" {
    const E = error.NonDeterministicEncoding;
    const D = error.DuplicateField;
    // CBOR, lenient and strict: {"limits": ...} is the field, with the keys of the map in the order given.
    const prefix = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xa0, 0x66, 'l', 'i', 'm', 'i', 't', 's' };
    const unsorted = prefix ++ [_]u8{ 0xa2, 0x61, 'w', 0x01, 0x61, 'r', 0x02 };
    const repeat = prefix ++ [_]u8{ 0xa2, 0x61, 'r', 0x01, 0x61, 'r', 0x02 };
    const long_first = prefix ++ [_]u8{ 0xa2, 0x62, 'a', 'a', 0x01, 0x61, 'b', 0x02 };
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(Maps, allocator, &unsorted, .{}, strict));
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(Maps, allocator, &long_first, .{}, strict));
    inline for (.{ zerde.cbor.Mode.lenient, zerde.cbor.Mode.strict }) |mode| {
        try std.testing.expectError(D, zerde.cbor.parseSliceWith(Maps, allocator, &repeat, .{}, .{ .mode = mode }));
    }
    const lenient = try zerde.cbor.parseSlice(Maps, allocator, &long_first);
    defer zerde.free(allocator, lenient);
    try std.testing.expect(lenient.limits.isSorted());
    try std.testing.expectEqualStrings("b", lenient.limits.entries[0].key);
    try std.testing.expectEqual(@as(?u32, 1), lenient.limits.get("aa"));
    const swapped = try zerde.cbor.parseSlice(Maps, allocator, &unsorted);
    defer zerde.free(allocator, swapped);
    try std.testing.expectEqual(@as(?u32, 2), swapped.limits.get("r"));
    try std.testing.expectEqual(@as(?u32, 1), swapped.limits.get("w"));

    // JSON has no mode and keeps no order: the entries are sorted, and a repeat anywhere in the map is refused.
    const ByKey = zerde.SortedMap(u8);
    const by_length = try zerde.json.parseSlice(ByKey, allocator, "{\"aa\":1,\"b\":2}");
    defer zerde.free(allocator, by_length);
    try std.testing.expectEqualStrings("b", by_length.entries[0].key);
    try std.testing.expectEqualStrings("aa", by_length.entries[1].key);
    try std.testing.expectEqual(@as(?u8, 1), by_length.get("aa"));
    try std.testing.expectError(D, zerde.json.parseSlice(ByKey, allocator, "{\"aa\":1,\"b\":2,\"aa\":3}"));
    try std.testing.expectError(D, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"a\":\"y\"},\"limits\":{}}"));
    // `\u0061` is `a`: a repeat of it, and an order that only holds for the spelling.
    try std.testing.expectError(D, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"\\u0061\":\"y\"},\"limits\":{}}"));
    const spelled = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"\\u0061\":\"x\",\"b\\n\":\"y\"},\"limits\":{}}");
    defer zerde.free(allocator, spelled);
    try std.testing.expectEqualStrings("y", spelled.labels.get("b\n").?);
    const escaped = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"\\u0063\\u0063\":\"y\",\"\\u0062\":\"z\"},\"limits\":{}}");
    defer zerde.free(allocator, escaped);
    try std.testing.expect(escaped.labels.isSorted());
    try std.testing.expectEqualStrings("y", escaped.labels.get("cc").?);
    // The same with the values failing after keys were read: nothing is left allocated (the testing allocator checks).
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\"},\"limits\":{\"\\u0061\":5,\"b\":101}}"));

    // A decode into the wire layout sorts the entries too, keys resolved through the memory.
    const text = "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"a\":\"z\"}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..text.len], text);
    const cfg = .{ .max_items = 64, .max_string_len = 16, .max_input_bytes = 4096 };
    const bound = comptime wire.maxArenaSize(zerde.json, LabelsOnly, .{}, cfg);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[text.len..][0..bound]);
    const w = try wire.decode(zerde.json, LabelsOnly, &arena, region.base(), region.bytes[0..text.len], .{}, cfg);
    const mem = region.memory();
    const entries = try mem.listOf(wire.Wire(Labels.Entry), w.labels.entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    for (entries, [_][]const u8{ "a", "b", "cc" }, [_][]const u8{ "z", "y", "x" }) |entry, key, value| {
        try std.testing.expectEqualStrings(key, try mem.bytesOf(entry.key));
        try std.testing.expectEqualStrings(value, try mem.bytesOf(entry.value));
    }
}

/// A JSON read of an unsorted sorted map, `DuplicateField` taken as the result it should be when `repeats`.
fn parseUnsortedLabels(failing: std.mem.Allocator, input: []const u8, repeats: bool) !void {
    const value = zerde.json.parseSlice(LabelsOnly, failing, input) catch |err| {
        if (repeats and err == error.DuplicateField) return;
        return err;
    };
    zerde.free(failing, value);
    if (repeats) return error.TestUnexpectedResult;
}

test "an unsorted sorted map read frees what it read, on a repeat and on every failed allocation" {
    try std.testing.checkAllAllocationFailures(moving_allocator, parseUnsortedLabels, .{ "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"a\":\"z\"}}", false });
    try std.testing.checkAllAllocationFailures(moving_allocator, parseUnsortedLabels, .{ "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"\\u0063c\":\"z\"}}", true });
}

test "a sorted map's bounds are checked before it is allocated, and its values have their own" {
    // Five labels where four are the most: refused from the map's head, with nothing allocated.
    var counting = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const five = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xa5, 0x61, 'a', 0x60, 0x61, 'b', 0x60, 0x61, 'c', 0x60, 0x61, 'd', 0x60, 0x61, 'e', 0x60, 0x66, 'l', 'i', 'm', 'i', 't', 's', 0xa0 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSliceAliasedWith(Maps, counting.allocator(), &five, .{}, strict));
    // An indefinite map is bounded as it is read.
    const indefinite = [_]u8{ 0xbf, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x61, 'a', 0x60, 0x61, 'b', 0x60, 0x61, 'c', 0x60, 0x61, 'd', 0x60, 0x61, 'e', 0x60, 0xff, 0x66, 'l', 'i', 'm', 'i', 't', 's', 0xa0, 0xff };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Maps, allocator, &indefinite));
    // The limits map allows three entries of at most 100.
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":101}}"));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":1,\"b\":2,\"c\":3,\"d\":4}}"));
    const ok = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":1,\"b\":2,\"c\":100}}");
    defer zerde.free(allocator, ok);
    try std.testing.expectEqual(@as(?u32, 100), ok.limits.get("c"));
}

test "a sorted map of more entries than max_len is refused at the first one over, before more is allocated" {
    // 200 sorted keys against max_len 3: an allocator that fails at the 50th allocation is never reached.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "{\"id\":1,\"labels\":{},\"limits\":{");
    for (0..200) |at| {
        if (at != 0) try text.append(allocator, ',');
        try text.print(allocator, "\"k{d:0>3}\":1", .{at});
    }
    try text.appendSlice(allocator, "}}");
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 50 });
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Maps, failing.allocator(), text.items));
    try std.testing.expect(failing.allocations <= 20);
    // The same through a decode into regions, which has nothing to grow into.
    var region: Region = .{};
    @memcpy(region.bytes[0..text.items.len], text.items);
    const cfg = .{ .max_items = 512, .max_string_len = 16, .max_input_bytes = 4096 };
    const sizes = comptime wire.regionSizes(zerde.json, Maps, .{}, cfg);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    try std.testing.expectError(error.LengthOutOfBounds, wire.decodeInto(zerde.json, Maps, region.bytes[8192..][0..sizes.output], &scratch, region.base(), region.bytes[0..text.items.len], .{}, cfg));
}

const LabelsOnly = struct {
    labels: Labels,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .labels = .{ .max_len = 4 } } };
};

test "a lenient CBOR sorted map decodes within exactly regionSizes: its keys are not recorded for a repeat check" {
    const cfg = .{ .mode = zerde.cbor.Mode.lenient, .max_input_bytes = 256, .max_items = 64, .max_string_len = 16 };
    const sizes = comptime wire.regionSizes(zerde.cbor, LabelsOnly, .{}, cfg);
    // Indefinite maps with definite keys, and with chunked keys; the bound must hold for both.
    const plain = [_]u8{ 0xbf, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x61, 'a', 0x61, 'x', 0x61, 'b', 0x61, 'x', 0x61, 'c', 0x61, 'x', 0x61, 'd', 0x61, 'x', 0xff, 0xff };
    const chunked = [_]u8{ 0xbf, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x7f, 0x61, 'a', 0xff, 0x61, 'x', 0x7f, 0x61, 'b', 0xff, 0x61, 'x', 0x7f, 0x61, 'c', 0xff, 0x61, 'x', 0x7f, 0x61, 'd', 0xff, 0x61, 'x', 0xff, 0xff };
    inline for (.{ &plain, &chunked }) |input| {
        var region: [2048]u8 align(16) = undefined;
        @memcpy(region[0..input.len], input);
        var scratch: [sizes.scratch]u8 align(16) = undefined;
        const decoded = try wire.decodeInto(zerde.cbor, LabelsOnly, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.len], .{}, cfg);
        try std.testing.expectEqual(@as(u32, 4), decoded.value.labels.entries.len);
    }
    // A repeat and a disorder are still refused, by the order of the keys.
    var repeat = plain;
    repeat[14] = 'a';
    var region: [2048]u8 align(16) = undefined;
    @memcpy(region[0..repeat.len], &repeat);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    try std.testing.expectError(error.DuplicateField, wire.decodeInto(zerde.cbor, LabelsOnly, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..repeat.len], .{}, cfg));
}

test "a sorted map decodes into the wire layout with its keys in the input, and its arena bound holds" {
    var out = try writeCbor(sampleMaps(), .{}, .{ .deterministic = true });
    defer out.deinit();
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .max_items = 64, .max_string_len = 64, .max_input_bytes = 4096 };
    const bound = comptime wire.maxArenaSize(zerde.cbor, Maps, .{}, cfg);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..][0..bound]);
    const w = try wire.decode(zerde.cbor, Maps, &arena, region.base(), region.bytes[0..len], .{}, cfg);
    const mem = region.memory();
    const entries = try mem.listOf(wire.Wire(Labels.Entry), w.labels.entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    // A key is a span of the input and a value is its own layout: nothing was copied but the array of entries.
    const key = try mem.bytesOf(entries[1].key);
    try std.testing.expectEqualStrings("b", key);
    try std.testing.expect(@intFromPtr(key.ptr) >= region.base() and @intFromPtr(key.ptr) < region.base() + len);
    try std.testing.expectEqualStrings("yy", try mem.bytesOf(entries[1].value));
    try std.testing.expect(arena.end_index <= bound);
    // And back to the bytes it came from.
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    var scratch: [1024]u8 = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    try wire.encode(zerde.cbor, Maps, &scratch_arena, mem, w, &again.writer, .{}, .{ .deterministic = true }, cfg);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "a wire value from outside is not trusted: spans outside the memory or misaligned are refused" {
    var region: Region = .{};
    var other: [64]u8 align(16) = undefined;
    const mem = region.memory();
    var arena_buffer: [1024]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&arena_buffer);
    const Effect = wire.Wire(WireEffect);
    const Holder = struct { xs: []const u32, names: []const []const u8 };
    const HolderWire = wire.Wire(Holder);
    // Inside the region, aligned: fine.
    @memcpy(region.bytes[0..4], &[4]u8{ 1, 0, 0, 0 });
    var w = std.mem.zeroes(HolderWire);
    w.xs = .{ .offset = 0, .len = 1 };
    try std.testing.expectEqualSlices(u32, &.{1}, (try wire.fromWire(Holder, null, arena.allocator(), mem, w)).xs);
    // Past the end, before the start, misaligned, and a sum that overflows.
    w.xs = .{ .offset = region.bytes.len - 2, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    w.xs = .{ .offset = 2, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    w.xs = .{ .offset = std.math.maxInt(u32), .len = std.math.maxInt(u32) };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    const low_mem: wire.Memory = .{ .base = mem.base -% 1, .regions = mem.regions };
    w.xs = .{ .offset = 0, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), low_mem, w));
    // Before the start of the region is refused for bytes too, which have no alignment to refuse it.
    try std.testing.expectError(error.OffsetOutOfRange, low_mem.bytesOf(.{ .offset = 0, .len = 1 }));
    try std.testing.expectEqual(@as(usize, 1), (try mem.bytesOf(.{ .offset = 0, .len = 1 })).len);
    // Memory the caller did not name is refused even when it is real.
    const outside: wire.Memory = .{ .base = @intFromPtr(&other), .regions = mem.regions };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), outside, w));
    // A text span is checked the same way, and so is the span of an inner list.
    var names = std.mem.zeroes(Effect);
    _ = &names;
    w.xs = .{ .offset = 0, .len = 0 };
    w.names = .{ .offset = 4, .len = 1 };
    @memset(region.bytes[4..12], 0);
    try std.testing.expectEqual(@as(usize, 0), (try wire.fromWire(Holder, null, arena.allocator(), mem, w)).names[0].len);
    @memset(region.bytes[4..12], 0xff);
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    // A tag that names nothing, an enum value and a presence byte that mean nothing.
    var bad = std.mem.zeroes(Effect);
    bad.tag = 9;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(WireEffect, null, arena.allocator(), mem, bad));
    var level = std.mem.zeroes(wire.Wire(WireRecord));
    level.level = 99;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(WireRecord, null, arena.allocator(), mem, level));
    var presence = std.mem.zeroes(wire.Wire(?u32));
    presence.present = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(?u32, null, arena.allocator(), mem, presence));
    presence.present = 1;
    presence.value = 5;
    try std.testing.expectEqual(@as(?u32, 5), try wire.fromWire(?u32, null, arena.allocator(), mem, presence));
    // A zero length is no memory: it needs no region and makes no pointer.
    const none: wire.Memory = .{ .base = 0, .regions = &.{} };
    try std.testing.expectEqual(@as(usize, 0), (try none.bytesOf(.{ .offset = 0, .len = 0 })).len);
    // spanOf and the base.
    const text = "hello";
    const span = try wire.spanOf(@intFromPtr(text), text[1..4]);
    try std.testing.expectEqual(@as(u32, 1), span.offset);
    const here: wire.Memory = .{ .base = @intFromPtr(text), .regions = &.{text} };
    try std.testing.expectEqualStrings("ell", try here.bytesOf(span));
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 0 }, try wire.spanOf(1234, &.{}));
    try std.testing.expectError(error.OffsetOutOfRange, wire.spanOf(@intFromPtr(text) -% 0xffff_fffe, text[0..5]));
    try std.testing.expectError(error.OffsetOutOfRange, wire.spanOf(@intFromPtr(text) + 1, text));
}

test "the rules of the schema apply to a wire decode, and an offset that does not fit is an error" {
    const msg = sampleMsg();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, msg, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    const cfg = .{ .max_string_len = 64, .max_items = 256 };
    // A field bound refuses: five effects, at most four.
    var five: std.ArrayList(WireEffect) = .empty;
    defer five.deinit(allocator);
    for (0..5) |_| try five.append(allocator, .noop);
    var big = msg;
    big.effects = five.items;
    var big_out: std.Io.Writer.Allocating = .init(allocator);
    defer big_out.deinit();
    try zerde.serializeWith(zerde.cbor, &big_out.writer, big, .{}, .{ .deterministic = true });
    @memcpy(region.bytes[0..big_out.written().len], big_out.written());
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.cbor, WireMsg, &arena, region.base(), region.bytes[0..big_out.written().len], .{}, cfg));

    // Strict mode refuses a non-deterministic input.
    var lenient = std.ArrayList(u8).empty;
    defer lenient.deinit(allocator);
    try lenient.append(allocator, 0xbf);
    try lenient.appendSlice(allocator, out.written()[1..]);
    try lenient.append(allocator, 0xff);
    @memcpy(region.bytes[0..lenient.items.len], lenient.items);
    arena.reset();
    try std.testing.expectError(error.NonDeterministicEncoding, wire.decode(zerde.cbor, WireMsg, &arena, region.base(), region.bytes[0..lenient.items.len], .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 256 }));

    // The base: before the input is an error, and so is an offset beyond 32 bits (a native base of 0).
    @memcpy(region.bytes[0..len], out.written());
    arena.reset();
    try std.testing.expectError(error.OffsetOutOfRange, wire.decode(zerde.cbor, WireMsg, &arena, region.base() + region.bytes.len, region.bytes[0..len], .{}, cfg));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    if (@sizeOf(usize) > 4) try std.testing.expectError(error.OffsetOutOfRange, wire.decode(zerde.cbor, WireMsg, &arena, 0, region.bytes[0..len], .{}, cfg));
    // Bytes after the message are not part of it.
    var trailing: [1024]u8 = undefined;
    @memcpy(trailing[0..len], out.written());
    trailing[len] = 0;
    try std.testing.expectError(error.TrailingCharacters, wire.decode(zerde.cbor, WireMsg, &arena, region.base(), trailing[0 .. len + 1], .{}, cfg));
}

test "a wire type read through the typed layer: Hooked, user_data and readTyped" {
    const Holder = struct {
        id: u8,
        effect: wire.Hooked(WireEffect),
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const effect = sampleMsg().effects[0];
    var enc: std.Io.Writer.Allocating = .init(allocator);
    defer enc.deinit();
    try zerde.serializeWith(zerde.cbor, &enc.writer, effect, .{}, .{ .deterministic = true });
    try out.writer.writeAll(&.{ 0xa2, 0x62, 'i', 'd', 0x03, 0x66, 'e', 'f', 'f', 'e', 'c', 't' });
    try out.writer.writeAll(enc.written());
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var fixed = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    var d = try zerde.cbor.sliceDeserializer(fixed.allocator(), region.bytes[0..len], .{});
    defer d.deinit(fixed.allocator());
    d.can_borrow_strings = true;
    d.user_data = region.base();
    const holder = try zerde.typed.deserialize(Holder, fixed.allocator(), &d, .{});
    try d.finish();
    try std.testing.expectEqual(@as(u8, 3), holder.id);
    try std.testing.expectEqual(@as(u8, 0), holder.effect.value.tag);
    try std.testing.expectEqualStrings("k1", try region.memory().bytesOf(holder.effect.value.payload.put.key));
    // Without user_data the base is 0, which a native address cannot be offset from.
    var plain = try zerde.cbor.sliceDeserializer(fixed.allocator(), region.bytes[0..len], .{});
    defer plain.deinit(fixed.allocator());
    plain.can_borrow_strings = true;
    if (@sizeOf(usize) > 4) try std.testing.expectError(error.OffsetOutOfRange, zerde.typed.deserialize(Holder, fixed.allocator(), &plain, .{}));
    // A call site's config for the inner type: HookedWith.
    const Renamed = struct { first_name: []const u8 };
    const Named = struct { person: wire.HookedWith(Renamed, .{ .rename_all = zerde.FieldCase.camelCase }) };
    var named_region: Region = .{};
    const named_input = "{\"person\":{\"firstName\":\"Ada\"}}";
    @memcpy(named_region.bytes[0..named_input.len], named_input);
    var named_arena = std.heap.FixedBufferAllocator.init(named_region.bytes[named_input.len..]);
    var named_d = try zerde.json.sliceDeserializer(named_arena.allocator(), named_region.bytes[0..named_input.len], .{});
    defer named_d.deinit(named_arena.allocator());
    named_d.can_borrow_strings = true;
    named_d.user_data = named_region.base();
    const named = try zerde.typed.deserialize(Named, named_arena.allocator(), &named_d, .{});
    try std.testing.expectEqualStrings("Ada", try named_region.memory().bytesOf(named.person.value.first_name));
    // readTyped only before the first event.
    var pull = try zerde.cbor.pullReader(allocator, enc.written(), .{});
    defer pull.deinit();
    _ = try pull.next();
    try std.testing.expectError(error.InvalidCborState, pull.readTyped(WireEffect, allocator, .{}));
    // The item is taken: the reader is done after it, in both formats.
    var taken = try zerde.cbor.pullReader(allocator, enc.written(), .{});
    defer taken.deinit();
    const typed_effect = try taken.readTyped(WireEffect, allocator, .{});
    defer zerde.free(allocator, typed_effect);
    try std.testing.expect((try taken.next()) == null);
    try std.testing.expectError(error.InvalidCborState, taken.readTyped(WireEffect, allocator, .{}));
    try taken.finish();
    var json_pull = try zerde.json.pullReader(allocator, "\"noop\"", .{});
    defer json_pull.deinit();
    _ = try json_pull.readTyped(WireEffect, allocator, .{});
    try std.testing.expect((try json_pull.next()) == null);
    try std.testing.expectError(error.InvalidJsonState, json_pull.readTyped(WireEffect, allocator, .{}));
    var json_started = try zerde.json.pullReader(allocator, "[1]", .{});
    defer json_started.deinit();
    _ = try json_started.next();
    try std.testing.expectError(error.InvalidJsonState, json_started.readTyped(WireEffect, allocator, .{}));
}

test "integer keys, a Raw and bounds in a wire type, and their keys in the description" {
    const Frame = struct {
        id: u16,
        meta: zerde.cbor.Raw,
        tags: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .id = .{ .key = 0 }, .meta = .{ .key = 1, .max_len = 32 }, .tags = .{ .key = 2, .max_len = 3 } } };
    };
    const node = comptime wire.describe(Frame, .{});
    try std.testing.expectEqual(@as(i128, 2), @as(i128, node.members[2].wire.integer));
    try std.testing.expectEqual(zerde.reflect.Kind.raw, node.members[1].node.kind);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, Frame{ .id = 7, .meta = .{ .bytes = &.{ 0xa1, 0x61, 'k', 0x01 } }, .tags = "ab" }, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 32 };
    const w = try wire.decode(zerde.cbor, Frame, &arena, region.base(), region.bytes[0..len], .{}, cfg);
    try std.testing.expectEqual(@as(u16, 7), w.id);
    const meta_bytes = try region.memory().bytesOf(w.meta);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'k', 0x01 }, meta_bytes);
    // The raw span is the very bytes of the input: no copy, and the arena holds nothing for it.
    try std.testing.expect(@intFromPtr(meta_bytes.ptr) >= region.base() and @intFromPtr(meta_bytes.ptr) < region.base() + len);
    // A span must be reachable from the base, so the refused input lies in a region too (the field that is too
    // long is read after `meta`, whose span is made as it is read).
    const refused = [_]u8{ 0xa3, 0x00, 0x01, 0x01, 0xa0, 0x02, 0x64, 'a', 'b', 'c', 'd' };
    var bad: Region = .{};
    @memcpy(bad.bytes[0..refused.len], &refused);
    var bad_arena = std.heap.FixedBufferAllocator.init(bad.bytes[refused.len..]);
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.cbor, Frame, &bad_arena, bad.base(), bad.bytes[0..refused.len], .{}, cfg));
    try std.testing.expect(wire.maxArenaSize(zerde.cbor, Frame, .{}, cfg) > 0);
}

// ---- a wide schema needs no help with the comptime branch quota --------------------------------------------------

const QuotaKey = struct { name: []const u8, ver: u32, tags: []const u16 };
const QuotaSpan = union(enum) { point: zerde.ByteString, range: struct { start: zerde.ByteString, end: ?zerde.ByteString } };
const QuotaGuard = struct { span: QuotaSpan, shard: [16]u8, generation: u64, key: QuotaKey };
const QuotaRecord = struct { key: QuotaKey, payload: zerde.ByteString, meta: []const u8, guards: []const QuotaGuard, rev: ?u64 };
const QuotaEffect = union(enum) { put: QuotaRecord, delete: QuotaKey, touch: struct { key: QuotaKey, at: u64 } };
const QuotaResponse = union(enum) {
    v0: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v1: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v2: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v3: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v4: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v5: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v6: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v7: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v8: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v9: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v10: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v11: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    failed: struct { code: u16, message: []const u8, at: QuotaKey },
};

test "a wire type of a wide schema needs no comptime branch quota from the caller" {
    const W = wire.Wire(QuotaResponse);
    try std.testing.expect(@sizeOf(W) > 0);
    // The walk of both directions compiles and runs on it.
    const input = "{\"failed\":{\"code\":9,\"message\":\"no\",\"at\":{\"name\":\"k\",\"ver\":1,\"tags\":[1,2]}}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    const w = try wire.decode(zerde.json, QuotaResponse, &arena, region.base(), region.bytes[0..input.len], .{}, .{});
    try std.testing.expectEqual(@as(u8, 12), w.tag);
    try std.testing.expectEqual(@as(u16, 9), w.payload.failed.code);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wire.encode(zerde.json, QuotaResponse, &arena, region.memory(), w, &out.writer, .{}, .{}, .{ .max_items = 64 });
    try std.testing.expectEqualStrings(input, out.written());
}

// ---- the arena bound against adversarial input; bools; limits while a JSON string is read --------------------------

/// Decodes `input` into an arena of exactly `bound` bytes, placed after the input, and says how much it took.
fn decodeWithin(comptime Format: type, comptime T: type, comptime bound: usize, input: []const u8, comptime format_cfg: anytype) !usize {
    const region = try allocator.alignedAlloc(u8, .@"16", input.len + bound);
    defer allocator.free(region);
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    _ = try wire.decode(Format, T, &arena, @intFromPtr(region.ptr), region[0..input.len], .{}, format_cfg);
    return arena.end_index;
}

test "a JSON string over its max_len is LengthOutOfBounds, not an arena that ran out" {
    const Capped = struct {
        t: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .t = .{ .max_len = 4 } } };
    };
    const cfg = .{ .max_string_len = 4096, .max_items = 16 };
    const bound = comptime wire.maxArenaSize(zerde.json, Capped, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"t\":\"");
    for (0..3000) |_| try input.appendSlice(allocator, "\\n");
    try input.appendSlice(allocator, "\"}");
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.json, Capped, bound, input.items, cfg));
    // The typed read says the same without an arena of any size.
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Capped, allocator, input.items));
    // Within the bound, escaped, it reads.
    _ = try decodeWithin(zerde.json, Capped, bound, "{\"t\":\"\\n\\n\\n\\n\"}", cfg);
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.json, Capped, bound, "{\"t\":\"\\n\\n\\n\\n\\n\"}", cfg));
    // A field with no max_len keeps the config's limit and its error.
    const Free = struct { t: []const u8 };
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Free, allocator, input.items, .{}, .{ .max_string_len = 100 }));
    // Bytes in base64: the bound is on the decoded bytes, and the token is a third longer.
    const BlobBound = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 6 } } };
    };
    const six = try zerde.json.parseSliceWith(BlobBound, allocator, "{\"b\":\"AAECAwQF\"}", .{}, .{ .bytes = .base64 });
    defer zerde.free(allocator, six);
    try std.testing.expectEqual(@as(usize, 6), six.b.bytes.len);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(BlobBound, allocator, "{\"b\":\"AAECAwQFBg==\"}", .{}, .{ .bytes = .base64 }));
    var long_blob: std.ArrayList(u8) = .empty;
    defer long_blob.deinit(allocator);
    try long_blob.appendSlice(allocator, "{\"b\":\"");
    for (0..2000) |_| try long_blob.appendSlice(allocator, "AAAA");
    try long_blob.appendSlice(allocator, "\"}");
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(BlobBound, allocator, long_blob.items, .{}, .{ .bytes = .base64 }));
}

test "nested lists share the max_items budget, and the bound holds for the input that spends it all" {
    const Nested = struct {
        grid: []const []const u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .max_items = 256, .max_string_len = 64 };
    const bound = comptime wire.maxArenaSize(zerde.json, Nested, .{}, cfg);
    // One budget, not one per level: well under the per-level product (256 * (3 * 256 + 32) * 4 = 800 KB).
    try std.testing.expect(bound < 40_000);
    try std.testing.expect(bound > 8_000);
    // Worst shapes: every item a list of one, one list of all the items, and in between.
    inline for (.{ 1, 3, 20, 120 }) |per_list| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, "{\"grid\":[");
        // Each list is one item and so is each number: 256 items in the whole input, counting the object and its key.
        var items: usize = 3;
        var first = true;
        while (items + 1 + per_list <= 256) : (items += 1 + per_list) {
            if (!first) try input.append(allocator, ',');
            first = false;
            try input.append(allocator, '[');
            for (0..per_list) |k| {
                if (k != 0) try input.append(allocator, ',');
                try input.append(allocator, '7');
            }
            try input.append(allocator, ']');
        }
        try input.appendSlice(allocator, "]}");
        const used = try decodeWithin(zerde.json, Nested, bound, input.items, cfg);
        try std.testing.expect(used <= bound);
    }
    // One more item than the budget is refused by the reader, not by the arena.
    var over: std.ArrayList(u8) = .empty;
    defer over.deinit(allocator);
    try over.appendSlice(allocator, "{\"grid\":[[");
    for (0..260) |k| {
        if (k != 0) try over.append(allocator, ',');
        try over.append(allocator, '1');
    }
    try over.appendSlice(allocator, "]]}");
    try std.testing.expectError(error.TooManyItems, decodeWithin(zerde.json, Nested, bound, over.items, cfg));
    // A field with its own max_len is charged in full per element, and still bounded.
    const Own = struct {
        rows: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 3, .elem = .{ .max_len = 5 } } } };
    };
    const own_bound = comptime wire.maxArenaSize(zerde.json, Own, .{}, .{ .max_string_len = 64, .max_items = 64 });
    _ = try decodeWithin(zerde.json, Own, own_bound, "{\"rows\":[\"\\n\\n\\n\\n\\n\",\"\\t\\t\\t\\t\\t\",\"\\r\\r\\r\\r\\r\"]}", .{ .max_string_len = 64, .max_items = 64 });
}

test "the bound holds for a raw item built to cost the reader most" {
    const Held = struct {
        meta: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .meta = .{ .max_len = 600 } } };
    };
    const cfg = .{ .max_depth = 16, .max_items = 100_000, .max_string_len = 600 };
    const bound = comptime wire.maxArenaSize(zerde.cbor, Held, .{}, cfg);
    // A map whose key is a map whose key is a map...: each level is a key holding the one inside it, and
    // so is recorded in canonical form again at every level. `a1 <key> 00` is four bytes more per level.
    var item: std.ArrayList(u8) = .empty;
    defer item.deinit(allocator);
    const levels = 14;
    for (0..levels) |_| try item.appendSlice(allocator, &.{0xa1});
    try item.appendSlice(allocator, &.{ 0x61, 'k' });
    for (0..levels) |_| try item.appendSlice(allocator, &.{0x00});
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a' });
    try input.appendSlice(allocator, item.items);
    const used = try decodeWithin(zerde.cbor, Held, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // Many small maps in one item: the records, not the key bytes.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(allocator);
    try wide.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a', 0x99, 0x00, 0x60 });
    for (0..96) |_| try wide.appendSlice(allocator, &.{ 0xa1, 0x00, 0x00 });
    // 96 maps of one entry in an array of 96: 0x99 0x00 0x60 is 96 items.
    const used_wide = try decodeWithin(zerde.cbor, Held, bound, wide.items, cfg);
    try std.testing.expect(used_wide <= bound);
    // Over the field's max_len is refused by the field, before the reader records anything.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a', 0x99, 0x01, 0xf4 });
    for (0..500) |_| try big.appendSlice(allocator, &.{ 0xa1, 0x00, 0x00 });
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.cbor, Held, bound, big.items, cfg));
}

test "a union is charged at its worst variant, and a variant that fails halfway leaves the arena as it was" {
    const Light = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const HeavyBound = struct {
        rows: []const WireRecord,
        text: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 2 }, .text = .{ .max_len = 8 } } };
    };
    const Choice = union(enum) {
        heavy: HeavyBound,
        light: Light,
        plain,
    };
    const Picks = struct {
        picks: []const Choice,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .picks = .{ .max_len = 3 } } };
    };
    const cfg = .{ .max_string_len = 64, .max_items = 256 };
    const bound = comptime wire.maxArenaSize(zerde.json, Picks, .{}, cfg);
    // The heaviest variant, three times, with every string escaped.
    const record = "{\"key\":\"\\n\\n\",\"kind\":\"\\t\\t\",\"revision\":1,\"meta\":\"\\r\",\"level\":7,\"ratio\":1.5,\"flag\":true}";
    const heavy = "{\"heavy\":{\"rows\":[" ++ record ++ "," ++ record ++ "],\"text\":\"\\n\\n\\n\\n\\n\\n\\n\\n\"}}";
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"picks\":[" ++ heavy ++ "," ++ heavy ++ "," ++ heavy ++ "]}");
    const used = try decodeWithin(zerde.json, Picks, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // A variant that fails after it allocated: the next decode in the same arena starts where this one did.
    var region: Region = .{};
    const bad = "{\"picks\":[" ++ heavy ++ ",{\"heavy\":{\"rows\":[],\"text\":\"toolongtext\"}}]}";
    @memcpy(region.bytes[0..bad.len], bad);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[bad.len..][0..bound]);
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.json, Picks, &arena, region.base(), region.bytes[0..bad.len], .{}, cfg));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    // Two variants in one object, a variant named twice, and an unknown variant: errors, with the same restore.
    inline for (.{ "{\"picks\":[{\"light\":{\"n\":1},\"plain\":null}]}", "{\"picks\":[{\"light\":{\"n\":1},\"light\":{\"n\":2}}]}", "{\"picks\":[{\"nope\":1}]}" }) |text| {
        @memcpy(region.bytes[0..text.len], text);
        try std.testing.expect(std.meta.isError(wire.decode(zerde.json, Picks, &arena, region.base(), region.bytes[0..text.len], .{}, cfg)));
        try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    }
}

test "a bool on the wire is 0 or 1, and anything else is refused, alone or in a list" {
    const Flags = struct { flag: bool, flags: []const bool, pair: [2]bool };
    try std.testing.expect(wire.Wire(bool) == u8);
    var region: Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[256..]);
    const mem = region.memory();
    const good = try wire.toWire(Flags, arena.allocator(), mem.base, .{ .flag = true, .flags = &.{ true, false, true }, .pair = .{ false, true } });
    try std.testing.expectEqual(@as(u8, 1), good.flag);
    try std.testing.expectEqual(@as([2]u8, .{ 0, 1 }), good.pair);
    const back = try wire.fromWire(Flags, null, arena.allocator(), mem, good);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true }, back.flags);
    // A byte that is neither, in each place a bool can be.
    var bad = good;
    bad.flag = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, bad));
    bad = good;
    bad.pair[1] = 7;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, bad));
    const list = try wire.Memory.resolve(mem, good.flags, 1, 1);
    @constCast(list)[1] = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, good));
    // And through encode: nothing is written for it that a reader would take for a bool.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var scratch: [512]u8 = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    try std.testing.expectError(error.InvalidTag, wire.encode(zerde.json, Flags, &scratch_arena, mem, good, &out.writer, .{}, .{}, .{ .max_items = 16 }));
}

// ---- the arena bound is within a small factor of the worst the input can cost ------------------------------------

fn Request(comptime R: type) type {
    const Effect = struct {
        key: zerde.ByteString,
        record_type: []const u8,
        payload: zerde.ByteString,
        meta: R,
        note: ?zerde.ByteString = null,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{
            .key = .{ .max_len = 1024 },
            .record_type = .{ .min_len = 1, .max_len = 63 },
            .payload = .{ .max_len = 262144 },
            .meta = .{ .max_len = 16384 },
            .note = .{ .optional = .absent, .max_len = 16384 },
        } };
    };
    return struct {
        effects: []const Effect,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .effects = .{ .max_len = 64 } } };
    };
}

test "a CBOR request's bound is small next to its field bounds, and holds for chunked strings and nested raw keys" {
    const Req = Request(zerde.cbor.Raw);
    const cfg = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16 };
    const bound = comptime wire.maxArenaSize(zerde.cbor, Req, .{}, cfg);
    // The fields alone allow 64 effects of 262144 + 16384 + ... bytes: tens of megabytes. The input is 32 KiB.
    // Chunked text everywhere, as many chunks as the input holds: each string is assembled in the arena.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x98, 64 });
    for (0..64) |_| {
        try input.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x5f, 0x41, 1, 0x41, 2, 0xff });
        try input.appendSlice(allocator, &.{ 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x7f, 0x61, 'a', 0x61, 'b', 0xff });
        try input.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x5f, 0x41, 1, 0xff });
        try input.appendSlice(allocator, &.{ 0x64, 'm', 'e', 't', 'a', 0xa0 });
    }
    const used = try decodeWithin(zerde.cbor, Req, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // One effect whose raw meta is a chain of maps used as keys, as deep as the config allows.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81, 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a', 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x64, 'm', 'e', 't', 'a' });
    // meta = { K(0): 0 } with K(i) = { K(i + 1): 0 } and, innermost, a map of 3000 entries: every level's key holds all
    // of that, and only the outermost is made canonical.
    var level: std.ArrayList(u8) = .empty;
    defer level.deinit(allocator);
    try level.appendSlice(allocator, &.{ 0xb9, 0x0b, 0xb8 });
    for (0..3000) |key| try level.appendSlice(allocator, &.{ 0x19, @intCast(key >> 8), @intCast(key & 0xff), 0x00 });
    for (0..10) |_| {
        var next: std.ArrayList(u8) = .empty;
        try next.append(allocator, 0xa1);
        try next.appendSlice(allocator, level.items);
        try next.append(allocator, 0x00);
        level.deinit(allocator);
        level = next;
    }
    try deep.append(allocator, 0xa1);
    try deep.appendSlice(allocator, level.items);
    try deep.append(allocator, 0x00);
    const deep_used = try decodeWithin(zerde.cbor, Req, bound, deep.items, cfg);
    try std.testing.expect(deep_used <= bound);
    // The input the bound relies on is enforced.
    var big: [40000]u8 = undefined;
    @memset(&big, 0);
    try std.testing.expectError(error.InputTooLarge, decodeWithin(zerde.cbor, Req, bound, &big, cfg));
}

test "a JSON request's bound holds for escaped strings and base64 bytes, as many as the input allows" {
    const Req = Request([]const u8);
    const cfg = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .bytes = zerde.json.BytesEncoding.base64 };
    const bound = comptime wire.maxArenaSize(zerde.json, Req, .{}, cfg);
    try std.testing.expect(bound < 1_500_000);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try input.append(allocator, ',');
        // Escaped text in every string, base64 in every byte string, within what 32 KiB holds in 64 effects.
        try input.appendSlice(allocator, "{\"key\":\"AAEC\",\"record_type\":\"\\n\\n\",\"payload\":\"AAECAwQFBgcICQoL\",\"meta\":\"\\t\\t\\t\\t\\t\\t\\t\\t\",\"note\":\"AAEC\"}");
    }
    try input.appendSlice(allocator, "]}");
    try std.testing.expect(input.items.len <= 32768);
    const used = try decodeWithin(zerde.json, Req, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // Many tiny escaped strings: each costs a buffer's first capacity, so the count is what the bound must charge.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try many.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try many.append(allocator, ',');
        try many.appendSlice(allocator, "{\"key\":\"AA\\/\\/\",\"record_type\":\"\\n\",\"payload\":\"AA\\/\\/\",\"meta\":\"\\n\",\"note\":\"AA\\/\\/\"}");
    }
    try many.appendSlice(allocator, "]}");
    const many_used = try decodeWithin(zerde.json, Req, bound, many.items, cfg);
    try std.testing.expect(many_used <= bound);
    // The worst the input can do: base64 in every payload with one escape to force a rewrite, so each is
    // built as a token and decoded. 1.75 times the input, and the bound is under twice that.
    var worst: std.ArrayList(u8) = .empty;
    defer worst.deinit(allocator);
    try worst.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try worst.append(allocator, ',');
        try worst.appendSlice(allocator, "{\"key\":\"\",\"record_type\":\"a\",\"payload\":\"");
        for (0..396) |_| try worst.append(allocator, 'A');
        try worst.appendSlice(allocator, "\\/AAA\",\"meta\":\"\"}");
    }
    try worst.appendSlice(allocator, "]}");
    try std.testing.expect(worst.items.len <= 32768);
    const worst_used = try decodeWithin(zerde.json, Req, bound, worst.items, cfg);
    try std.testing.expect(worst_used <= bound);
    try std.testing.expect(worst_used * 3 > bound);
}

test "arena bound figures, from small schemas, for the parts of the model" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const Row = struct {
        a: u32,
        b: u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Rows = struct {
        rows: []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 10 } } };
    };
    const Text = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    const Blob2 = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 90 } } };
    };
    const Raws = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
    };
    const Pool = struct {
        grid: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Times = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 5, .elem = .{ .max_len = 20 } } } };
    };
    // Worked by hand: a list of ten 8-byte rows grows through one capacity of 17 (17 * 8 + 3 bytes), is copied to
    // its exact size (83) and its wire array is 10 * 8 + 16; and the slack is 256.
    try std.testing.expectEqual(@as(usize, 139 + 83 + 256), wire.maxArenaSize(zerde.json, Rows, .{}, .{}));
    // A string of at most 100 bytes costs 100 (it is measured first and written once, exactly sized); with an input of 10 bytes
    // the strings hold at most 10.
    try std.testing.expectEqual(@as(usize, 100 + 256), wire.maxArenaSize(zerde.json, Text, .{}, .{}));
    try std.testing.expectEqual(@as(usize, 10 + 256), wire.maxArenaSize(zerde.json, Text, .{}, .{ .max_input_bytes = 10 }));
    // Two strings: both held.
    const Two = struct {
        a: []const u8,
        b: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .max_len = 100 }, .b = .{ .max_len = 40 } } };
    };
    try std.testing.expectEqual(@as(usize, 140 + 256), wire.maxArenaSize(zerde.json, Two, .{}, .{}));
    // Bytes: the 90 they decode to; the base64 is decoded from the input, or from its unescaped text a chunk at a time.
    try std.testing.expectEqual(@as(usize, 90 + 256), wire.maxArenaSize(zerde.json, Blob2, .{}, .{}));
    // A raw item of 400 bytes: its keys at 101 levels (four bytes each), or at the two the config allows below the
    // two that hold it; a raw item itself is never copied.
    try std.testing.expectEqual(@as(usize, 187419), wire.maxArenaSize(zerde.cbor, Raws, .{}, .{}));
    try std.testing.expectEqual(@as(usize, 24751), wire.maxArenaSize(zerde.cbor, Raws, .{}, .{ .max_depth = 4 }));
    // Lists with no bound of their own share the one budget of 100 items, whatever the nesting.
    try std.testing.expectEqual(@as(usize, 8556), wire.maxArenaSize(zerde.json, Pool, .{}, .{ .max_items = 100, .max_string_len = 8 }));
    try std.testing.expect(wire.maxArenaSize(zerde.json, Pool, .{}, .{ .max_items = 200, .max_string_len = 8 }) > 8556);
    // Lists of lists with bounds of their own multiply: three lists of at most four rows each.
    const Nest = struct {
        rows: []const []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 3, .elem = .{ .max_len = 4 } } } };
    };
    // A list that draws on the budget, holding a struct with a list of its own bound: the 100 items of the budget each
    // cost a bounded list, once per item, not per level.
    const Held = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 5 } } };
    };
    const Drawn = struct {
        held: []const Held,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Ints = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // By hand: the outer list of 8-byte wire spans, 139 + 27; each of the three inner lists of 8-byte rows, 139 + 35.
    try std.testing.expectEqual(@as(usize, 166 + 3 * 174 + 256), wire.maxArenaSize(zerde.json, Nest, .{}, .{}));
    // The budget alone, per item: a list of one element costs (142 for 33 u32s grown to and copied) over two items.
    try std.testing.expectEqual(@as(usize, 71 * 100 + 256), wire.maxArenaSize(zerde.json, Ints, .{}, .{ .max_items = 100 }));
    // Charged per item: the array of 8-byte wire lists, grown and copied, over the items of the budget: 75 an item.
    try std.testing.expectEqual(@as(usize, 75 * 100 + 256), wire.maxArenaSize(zerde.json, Drawn, .{}, .{ .max_items = 100 }));
    // Strings in a list with a max_len and elem bounds: five of at most twenty bytes (the list of 8-byte spans grows through 139 and is copied to 43; 182 in all).
    try std.testing.expectEqual(@as(usize, 182 + 100 + 256), wire.maxArenaSize(zerde.json, Times, .{}, .{}));
}
// ---- a rewritten string is measured first and written once, at its exact length ---------------------------

/// The bytes of an arena that `input` decodes into, when it is given `size` bytes and no more.
fn decodeInExactly(comptime Format: type, comptime T: type, size: usize, input: []const u8, comptime format_cfg: anytype) !usize {
    const region = try allocator.alignedAlloc(u8, .@"16", input.len + size);
    defer allocator.free(region);
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    _ = try wire.decode(Format, T, &arena, @intFromPtr(region.ptr), region[0..input.len], .{}, format_cfg);
    return arena.end_index;
}

const TextBox = struct {
    s: []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
};
const BytesBox = struct {
    b: zerde.ByteString,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 1000 } } };
};
const BigBytes = struct {
    b: zerde.ByteString,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 4096 } } };
};

test "a JSON string with escapes and a chunked CBOR string are allocated once, at their length" {
    // "a", a newline, "b", é (two bytes) and an emoji from a surrogate pair: nine bytes, and an arena of nine bytes.
    try std.testing.expectEqual(@as(usize, 9), try decodeInExactly(zerde.json, TextBox, 9, "{\"s\":\"a\\nb\\u00e9\\ud83d\\ude00\"}", .{}));
    try std.testing.expectError(error.OutOfMemory, decodeInExactly(zerde.json, TextBox, 8, "{\"s\":\"a\\nb\\u00e9\\ud83d\\ude00\"}", .{}));
    // A CBOR string in three chunks: three bytes, one allocation.
    try std.testing.expectEqual(@as(usize, 3), try decodeInExactly(zerde.cbor, TextBox, 3, &.{ 0xa1, 0x61, 's', 0x7f, 0x61, 'a', 0x60, 0x62, 'b', 'c', 0xff }, .{}));
    // The bound is the length of the string.
    try std.testing.expectEqual(@as(usize, 100 + 256), wire.maxArenaSize(zerde.json, TextBox, .{}, .{}));
    // The errors are the ones the reader gave: a bad escape, a control character, a lone surrogate, bad UTF-8, a long string.
    try std.testing.expectError(error.InvalidStringEscape, decodeInExactly(zerde.json, TextBox, 64, "{\"s\":\"ab\\q\"}", .{}));
    try std.testing.expectError(error.InvalidStringCharacter, decodeInExactly(zerde.json, TextBox, 64, "{\"s\":\"a\\nb\x01\"}", .{}));
    try std.testing.expectError(error.InvalidUnicodeSurrogate, decodeInExactly(zerde.json, TextBox, 64, "{\"s\":\"a\\nb\\ud800\"}", .{}));
    try std.testing.expectError(error.InvalidUtf8, decodeInExactly(zerde.json, TextBox, 64, "{\"s\":\"a\\nb\xff\"}", .{}));
    try std.testing.expectError(error.UnexpectedEndOfInput, decodeInExactly(zerde.json, TextBox, 64, "{\"s\":\"a\\nb", .{}));
    try std.testing.expectError(error.LengthOutOfBounds, decodeInExactly(zerde.json, TextBox, 400, "{\"s\":\"\\n" ++ comptime longName(100, 'x') ++ "\"}", .{}));
    try std.testing.expectError(error.InvalidUtf8, decodeInExactly(zerde.cbor, TextBox, 64, &.{ 0xa1, 0x61, 's', 0x7f, 0x61, 'a', 0x61, 0xff, 0xff }, .{}));
    try std.testing.expectError(error.InvalidStringChunk, decodeInExactly(zerde.cbor, TextBox, 64, &.{ 0xa1, 0x61, 's', 0x7f, 0x41, 'a', 0xff }, .{}));
    // A skipped chunked string is checked and not allocated: the allocator given here fails on its first allocation.
    var none = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try zerde.cbor.validate(none.allocator(), &.{ 0x82, 0x7f, 0x61, 'a', 0x62, 'b', 'c', 0xff, 0x5f, 0x41, 1, 0xff });
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.validate(none.allocator(), &.{ 0x81, 0x7f, 0x61, 0xff, 0xff }));
    try std.testing.expectError(error.InvalidStringChunk, zerde.cbor.validate(none.allocator(), &.{ 0x81, 0x7f, 0x41, 'a', 0xff }));
}

test "base64 bytes in JSON are decoded from the input, or from their unescaped text, into one allocation of their length" {
    const std_cfg = .{ .bytes = zerde.json.BytesEncoding.base64 };
    const url_cfg = .{ .bytes = zerde.json.BytesEncoding.base64url };
    // "AA//AAAA" is six bytes whether or not its slashes are escaped, and an arena of six bytes is enough for both:
    // the escaped token is not built first.
    try std.testing.expectEqual(@as(usize, 6), try decodeInExactly(zerde.json, BytesBox, 6, "{\"b\":\"AA//AAAA\"}", std_cfg));
    try std.testing.expectEqual(@as(usize, 6), try decodeInExactly(zerde.json, BytesBox, 6, "{\"b\":\"AA\\/\\/AAAA\"}", std_cfg));
    // Padding that is escaped counts: "AA==" is one byte; and unpadded URL-safe text with a dash and an underscore.
    try std.testing.expectEqual(@as(usize, 1), try decodeInExactly(zerde.json, BytesBox, 1, "{\"b\":\"AA\\u003d\\u003d\"}", std_cfg));
    try std.testing.expectEqual(@as(usize, 3), try decodeInExactly(zerde.json, BytesBox, 3, "{\"b\":\"AA\\u002d_\"}", url_cfg));
    try std.testing.expectEqual(@as(usize, 2), try decodeInExactly(zerde.json, BytesBox, 2, "{\"b\":\"AA\\u0041\"}", url_cfg));
    // A long escaped token is decoded a chunk at a time and gives the same bytes as the same token with no escape.
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(allocator);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(allocator);
    try escaped.appendSlice(allocator, "{\"b\":\"");
    try plain.appendSlice(allocator, "{\"b\":\"");
    for (0..300) |index| {
        try escaped.appendSlice(allocator, if (index % 50 == 49) "AAAA\\/AAA" else "AAAAAAAAAAAA");
        try plain.appendSlice(allocator, if (index % 50 == 49) "AAAA/AAA" else "AAAAAAAAAAAA");
    }
    try escaped.appendSlice(allocator, "\"}");
    try plain.appendSlice(allocator, "\"}");
    var region: Region = .{};
    @memcpy(region.bytes[0..escaped.items.len], escaped.items);
    @memcpy(region.bytes[8192..][0..plain.items.len], plain.items);
    // 294 groups of nine bytes and six of six: 2,682 bytes, in an arena of exactly that.
    var arena_escaped = std.heap.FixedBufferAllocator.init(region.bytes[16384..][0..2682]);
    const from_escaped = try wire.decode(zerde.json, BigBytes, &arena_escaped, region.base(), region.bytes[0..escaped.items.len], .{}, std_cfg);
    var arena_plain = std.heap.FixedBufferAllocator.init(region.bytes[24576..][0..2682]);
    const from_plain = try wire.decode(zerde.json, BigBytes, &arena_plain, region.base(), region.bytes[8192..][0..plain.items.len], .{}, std_cfg);
    try std.testing.expectEqual(@as(u32, 2682), from_escaped.b.len);
    try std.testing.expectEqualSlices(u8, try region.memory().bytesOf(from_plain.b), try region.memory().bytesOf(from_escaped.b));
    // The slashes decoded to something: the groups are not all zero.
    try std.testing.expect(std.mem.indexOfNone(u8, try region.memory().bytesOf(from_escaped.b), &.{0}) != null);
    // Padding inside the token, at the end of a chunk, is not padding: the whole is refused, as a decode of it whole is.
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(allocator);
    try padded.appendSlice(allocator, "{\"b\":\"");
    for (0..63) |_| try padded.appendSlice(allocator, "AAAA");
    try padded.appendSlice(allocator, "AA==AAAA\\/AAA\"}");
    try std.testing.expectError(error.InvalidBytes, decodeInExactly(zerde.json, BytesBox, 400, padded.items, std_cfg));
    // Errors: a character outside the alphabet, a bad length, a bad escape, a token too long for max_len.
    try std.testing.expectError(error.InvalidBytes, decodeInExactly(zerde.json, BytesBox, 64, "{\"b\":\"AA\\n=\"}", std_cfg));
    try std.testing.expectError(error.InvalidBytes, decodeInExactly(zerde.json, BytesBox, 64, "{\"b\":\"AAA\\/A\"}", std_cfg));
    try std.testing.expectError(error.InvalidStringEscape, decodeInExactly(zerde.json, BytesBox, 64, "{\"b\":\"AA\\q\"}", std_cfg));
    try std.testing.expectError(error.InvalidBytes, decodeInExactly(zerde.json, BytesBox, 64, "{\"b\":\"A\"}", std_cfg));
    // A token longer than max_len allows is refused before anything is allocated for it (a bound of 1,000 bytes allows 1,340 characters; the arena here is 100).
    const too_long = "{\"b\":\"" ++ comptime longName(1345, 'A') ++ "\"}";
    try std.testing.expectError(error.LengthOutOfBounds, decodeInExactly(zerde.json, BytesBox, 100, too_long, std_cfg));
    // The bound is the bytes only.
    try std.testing.expectEqual(@as(usize, 1000 + 256), wire.maxArenaSize(zerde.json, BytesBox, .{}, std_cfg));
}

test "a long string that is rewritten fits an arena of exactly the bound, while its buffer grows and after" {
    const Long = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 2700 } } };
    };
    const cfg = .{ .max_string_len = 4096 };
    const bound = comptime wire.maxArenaSize(zerde.json, Long, .{}, cfg);
    // A rewritten string is written once, at its length, so it costs nothing more while it is built.
    try std.testing.expectEqual(@as(usize, 2700 + 256), bound);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(allocator);
    try plain.appendSlice(allocator, "{\"s\":\"");
    for (0..2699) |_| try plain.append(allocator, 'a');
    try plain.appendSlice(allocator, "\\n\"}");
    _ = try decodeWithin(zerde.json, Long, bound, plain.items, cfg);
    _ = try decodeWithin(zerde.json, Long, bound, plain.items, .{ .max_string_len = 4096, .max_input_bytes = 8192 });
    // Every byte an escape.
    var escapes: std.ArrayList(u8) = .empty;
    defer escapes.deinit(allocator);
    try escapes.appendSlice(allocator, "{\"s\":\"");
    for (0..2700) |_| try escapes.appendSlice(allocator, "\\n");
    try escapes.appendSlice(allocator, "\"}");
    _ = try decodeWithin(zerde.json, Long, bound, escapes.items, cfg);
    // CBOR chunks: one long and one short, and one byte each.
    var chunks: std.ArrayList(u8) = .empty;
    defer chunks.deinit(allocator);
    try chunks.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x7f, 0x79, 0x0a, 0x8b });
    for (0..2699) |_| try chunks.append(allocator, 'a');
    try chunks.appendSlice(allocator, &.{ 0x61, 'b', 0xff });
    _ = try decodeWithin(zerde.cbor, Long, bound, chunks.items, cfg);
    var singles: std.ArrayList(u8) = .empty;
    defer singles.deinit(allocator);
    try singles.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x7f });
    for (0..2700) |_| try singles.appendSlice(allocator, &.{ 0x61, 'a' });
    try singles.append(allocator, 0xff);
    _ = try decodeWithin(zerde.cbor, Long, bound, singles.items, cfg);

    // An optional and a union variant: the same, with 999 bytes and an escape.
    const Optional = struct {
        s: ?[]const u8 = null,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 1000, .optional = .absent } } };
    };
    const Variant = union(enum) { a: []const u8, b };
    const Holder2 = struct {
        v: Variant,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    var small: std.ArrayList(u8) = .empty;
    defer small.deinit(allocator);
    for (0..999) |_| try small.append(allocator, 'a');
    var optional_input: std.ArrayList(u8) = .empty;
    defer optional_input.deinit(allocator);
    try optional_input.appendSlice(allocator, "{\"s\":\"");
    try optional_input.appendSlice(allocator, small.items);
    try optional_input.appendSlice(allocator, "\\n\"}");
    const small_cfg = .{ .max_string_len = 1000 };
    _ = try decodeWithin(zerde.json, Optional, comptime wire.maxArenaSize(zerde.json, Optional, .{}, small_cfg), optional_input.items, small_cfg);
    var variant_input: std.ArrayList(u8) = .empty;
    defer variant_input.deinit(allocator);
    try variant_input.appendSlice(allocator, "{\"v\":{\"a\":\"");
    try variant_input.appendSlice(allocator, small.items);
    try variant_input.appendSlice(allocator, "\\n\"}}");
    _ = try decodeWithin(zerde.json, Holder2, comptime wire.maxArenaSize(zerde.json, Holder2, .{}, small_cfg), variant_input.items, small_cfg);
    // Base64 whose token is built and then decoded: 2700 bytes of bytes are a token of 3600.
    const Bytes = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 2700 } } };
    };
    const bytes_cfg = .{ .max_string_len = 8192, .bytes = zerde.json.BytesEncoding.base64 };
    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(allocator);
    try token.appendSlice(allocator, "{\"b\":\"");
    for (0..3596) |_| try token.append(allocator, 'A');
    try token.appendSlice(allocator, "\\/AAA\"}");
    _ = try decodeWithin(zerde.json, Bytes, comptime wire.maxArenaSize(zerde.json, Bytes, .{}, bytes_cfg), token.items, bytes_cfg);
}

// ---- pooled transient, union variant bounds, strict mode, large limits -----------------------------

test "a pooled list of long escaped strings fits an arena of exactly the bound" {
    const Pooled = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .max_items = 4, .max_string_len = 1000 };
    const bound = comptime wire.maxArenaSize(zerde.json, Pooled, .{}, cfg);
    // One string of 1000 bytes built while the list holds nothing else: its buffer is 1.5 times its length and 128 more.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"names\":[\"");
    for (0..999) |_| try input.append(allocator, 'a');
    try input.appendSlice(allocator, "\\n\"]}");
    const used = try decodeWithin(zerde.json, Pooled, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // The smallest arena that works is found by trying: it holds the string's buffer, 1.5 times its length. (The bound
    // charges each item of the budget a string, so the term for the buffer is not what decides it here; it is pinned
    // by the figure of a pooled string in the bound figures above.)
    var low: usize = 0;
    var high: usize = bound;
    while (low + 1 < high) {
        const middle = (low + high) / 2;
        const region = try allocator.alignedAlloc(u8, .@"16", input.items.len + middle);
        defer allocator.free(region);
        @memcpy(region[0..input.items.len], input.items);
        var arena = std.heap.FixedBufferAllocator.init(region[input.items.len..]);
        if (wire.decode(zerde.json, Pooled, &arena, @intFromPtr(region.ptr), region[0..input.items.len], .{}, cfg)) |_| {
            high = middle;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            low = middle;
        }
    }
    try std.testing.expect(high >= 1000);
    try std.testing.expect(high <= bound);
}

test "a bound set on a union variant applies to its payload, and to the arena bound" {
    const Choice = union(enum) {
        raw: zerde.cbor.Raw,
        text: []const u8,
        none,
        pub const serde = .{ .fields = .{ .raw = .{ .max_len = 64 }, .text = .{ .max_len = 5 } } };
    };
    const Holder = struct {
        c: Choice,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The typed read applies them.
    const ok = try zerde.cbor.parseSlice(Holder, allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x64, 't', 'e', 'x', 't', 0x65, 'h', 'e', 'l', 'l', 'o' });
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualStrings("hello", ok.c.text);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Holder, allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x64, 't', 'e', 'x', 't', 0x66, 'h', 'e', 'l', 'l', 'o', '!' }));
    var long_raw: std.ArrayList(u8) = .empty;
    defer long_raw.deinit(allocator);
    try long_raw.appendSlice(allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x63, 'r', 'a', 'w', 0x58, 100 });
    for (0..100) |_| try long_raw.append(allocator, 0);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Holder, allocator, long_raw.items));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(struct { c: union(enum) {
        text: []const u8,
        pub const serde = .{ .fields = .{ .text = .{ .max_len = 3 } } };
    } }, allocator, "{\"c\":{\"text\":\"abcd\"}}"));
    // The arena bound uses them: a 16 MiB string allowance does not make a 64-byte raw item cost 16 MiB.
    const loose = .{ .max_string_len = 16 * 1024 * 1024 };
    const bound = comptime wire.maxArenaSize(zerde.cbor, Holder, .{}, loose);
    try std.testing.expect(bound < 100_000);
    reflectVariantBounds: {
        const variants = comptime zerde.reflect.variants(Choice, .{});
        try std.testing.expectEqual(@as(usize, 64), variants[0].bounds.max_len);
        try std.testing.expectEqual(@as(usize, 5), variants[1].bounds.max_len);
        break :reflectVariantBounds;
    }
}

test "a strict read rewrites no string and builds no list: the bound says so" {
    const Req = Request(zerde.cbor.Raw);
    const lenient_cfg = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16 };
    const strict_cfg = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16, .mode = zerde.cbor.Mode.strict };
    const lenient = comptime wire.maxArenaSize(zerde.cbor, Req, .{}, lenient_cfg);
    const strict_bound = comptime wire.maxArenaSize(zerde.cbor, Req, .{}, strict_cfg);
    try std.testing.expect(strict_bound < lenient);
    // The effects list is a definite array of 64: 64 * 128 bytes of Effect and the wire copy, exactly, and the
    // reader's keys for a raw item; no string, no growth.
    try std.testing.expect(strict_bound < lenient - 2 * 32768 + 1);
    // Strict input at the worst: a deterministic raw item that is a chain of maps used as keys, in 64 effects of
    // definite strings and arrays, decoded into an arena of exactly the strict bound.
    var inner: std.ArrayList(u8) = .empty;
    defer inner.deinit(allocator);
    try inner.appendSlice(allocator, &.{ 0xb9, 0x0b, 0xb8 });
    for (0..3000) |key| {
        if (key < 24) {
            try inner.appendSlice(allocator, &.{ @intCast(key), 0x00 });
        } else if (key < 256) {
            try inner.appendSlice(allocator, &.{ 0x18, @intCast(key), 0x00 });
        } else {
            try inner.appendSlice(allocator, &.{ 0x19, @intCast(key >> 8), @intCast(key & 0xff), 0x00 });
        }
    }
    for (0..5) |_| {
        var next: std.ArrayList(u8) = .empty;
        try next.append(allocator, 0xa1);
        try next.appendSlice(allocator, inner.items);
        try next.append(allocator, 0x00);
        inner.deinit(allocator);
        inner = next;
    }
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81 });
    // An effect's keys in the order a strict read needs: key, meta, payload, record_type.
    try input.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a' });
    try input.appendSlice(allocator, inner.items);
    try input.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a' });
    const used = try decodeWithin(zerde.cbor, Req, strict_bound, input.items, strict_cfg);
    try std.testing.expect(used <= strict_bound);
    // Many effects, definite everything.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try many.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x98, 64 });
    for (0..64) |_| {
        try many.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a', 0xa0 });
        try many.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a' });
    }
    const used_many = try decodeWithin(zerde.cbor, Req, strict_bound, many.items, strict_cfg);
    try std.testing.expect(used_many <= strict_bound);
    // The lenient reader would have been refused what the strict bound relies on: chunked text is not strict.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81, 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a', 0xa0 });
    try chunked.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x7f, 0x61, 'a', 0xff });
    try std.testing.expectError(error.NonDeterministicEncoding, decodeWithin(zerde.cbor, Req, strict_bound, chunked.items, strict_cfg));
}

test "figures for a strict read, and for a union variant that holds a bounded list" {
    const Row = struct {
        a: u32,
        b: u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Rows = struct {
        rows: []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 10 } } };
    };
    const Text = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    const Blob3 = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 90 } } };
    };
    const strict_cfg = .{ .mode = zerde.cbor.Mode.strict };
    // Nothing is rewritten and each list is allocated once, at its exact size: 10 * 8 + 3, the wire array 10 * 8 + 16.
    try std.testing.expectEqual(@as(usize, 256), wire.maxArenaSize(zerde.cbor, Text, .{}, strict_cfg));
    // A raw item of a strict read keeps no key record: it costs nothing, and a lenient one is charged for them.
    const Raws4 = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
    };
    try std.testing.expectEqual(@as(usize, 256), wire.maxArenaSize(zerde.cbor, Raws4, .{}, strict_cfg));
    try std.testing.expect(wire.maxArenaSize(zerde.cbor, Raws4, .{}, .{}) > 100_000);
    // And it decodes a raw item of 130 integer keys in an arena of exactly that.
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(allocator);
    try keys.appendSlice(allocator, &.{ 0xa1, 0x61, 'r', 0xb8, 130 });
    for (0..130) |index| try keys.appendSlice(allocator, &.{ 0x18, @as(u8, @intCast(index + 24)), 0x00 });
    const used = try decodeWithin(zerde.cbor, Raws4, 256, keys.items, strict_cfg);
    try std.testing.expectEqual(@as(usize, 0), used);
    try std.testing.expectEqual(@as(usize, 256), wire.maxArenaSize(zerde.cbor, Blob3, .{}, strict_cfg));
    try std.testing.expectEqual(@as(usize, 83 + 256), wire.maxArenaSize(zerde.cbor, Rows, .{}, strict_cfg));
    // A strict list that draws on the budget costs its size and alignment per item.
    const Drawn = struct {
        xs: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try std.testing.expectEqual(@as(usize, (8 + 4) * 10 + 256), wire.maxArenaSize(zerde.cbor, Drawn, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 10 }));
    // A variant with a list of its own bound: typed 139 + 35, wire 4 * 8 + 16, with no budget needed.
    const Pick = union(enum) {
        rows: []const Row,
        none,
        pub const serde = .{ .fields = .{ .rows = .{ .max_len = 4 } } };
    };
    try std.testing.expectEqual(@as(usize, 139 + 35 + 256), wire.maxArenaSize(zerde.json, Pick, .{}, .{}));
}

test "the bound is computed in 64 bits, so limits that overflow a 32-bit usize do not stop it" {
    const Big = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 4096 } } };
    };
    // 4,096 strings of 4 MiB each is 16 GiB by the fields; the input of 8 MiB is what the bound rests on.
    const cfg = .{ .max_items = 8192, .max_string_len = 4 * 1024 * 1024, .max_input_bytes = 8 * 1024 * 1024 };
    const bound = comptime wire.maxArenaSize(zerde.json, Big, .{}, cfg);
    try std.testing.expect(bound > 8 * 1024 * 1024 and bound < 16 * 1024 * 1024);
    // (19,227,081 on a 64-bit target and 19,043,431 on wasm32, where slices are half the size: the arithmetic is in 64 bits.)
}

// ---- keys of open union maps, the format decides strictness -----------------------------------------

fn NestedUnion(comptime depth: usize) type {
    if (depth == 0) return union(enum) { leaf: u8 };
    return union(enum) { next: NestedUnion(depth - 1), leaf: u8 };
}

fn nestedUnionInput(comptime depth: usize, out: *std.ArrayList(u8)) !void {
    // {"next": {"next": ... {"leaf": 1}}} in deterministic CBOR (keys of equal length, one entry each).
    for (0..depth) |_| try out.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'e', 'x', 't' });
    try out.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
}

test "a union's key is not allocated: eight nested unions fit the bound of a schema without any, in both modes" {
    const Root = struct {
        u: NestedUnion(8),
        pub const serde = .{ .deny_unknown_fields = true };
    };
    inline for (.{ .lenient, .strict }) |mode| {
        const cfg = .{ .mode = if (mode == .strict) zerde.cbor.Mode.strict else zerde.cbor.Mode.lenient };
        const bound = comptime wire.maxArenaSize(zerde.cbor, Root, .{}, cfg);
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'u' });
        try nestedUnionInput(8, &input);
        const used = try decodeWithin(zerde.cbor, Root, bound, input.items, cfg);
        try std.testing.expect(used <= bound);
    }
    // The bound has no term for the keys, in either format.
    try std.testing.expectEqual(@as(usize, 256), wire.maxArenaSize(zerde.cbor, Root, .{}, .{}));
    try std.testing.expectEqual(@as(usize, 256), wire.maxArenaSize(zerde.json, Root, .{}, .{}));
}

test "figures: a field's own limit against the config's" {
    // The field's max_len and the config's max_string_len: the smaller is the bound (50).
    const Both = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    try std.testing.expectEqual(@as(usize, 50 + 256), wire.maxArenaSize(zerde.json, Both, .{}, .{ .max_string_len = 50 }));
}

const RecTree = union(enum) {
    node: []const RecTree,
    leaf: u8,
};

test "a union that recurses through a list is charged down to max_depth and no further" {
    const Holder3 = struct {
        t: RecTree,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .max_depth = 11, .max_items = 64 };
    const bound = comptime wire.maxArenaSize(zerde.cbor, Holder3, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 't' });
    for (0..4) |_| try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'o', 'd', 'e', 0x81 });
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
    const used = try decodeWithin(zerde.cbor, Holder3, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // Deeper than max_depth is refused by the reader, not by the arena.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, &.{ 0xa1, 0x61, 't' });
    for (0..9) |_| try deep.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'o', 'd', 'e', 0x81 });
    try deep.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
    try std.testing.expectError(error.CborNestingTooDeep, decodeWithin(zerde.cbor, Holder3, bound, deep.items, cfg));
}

// ---- keys are compared where they are read, and never allocated -------------------------------------------------

fn longName(comptime length: usize, comptime fill: u8) []const u8 {
    const bytes: [length]u8 = @splat(fill);
    return &bytes;
}

const Named60 = union(enum) {
    sixty: []const u32,
    other: u8,
    pub const serde = .{ .fields = .{ .sixty = .{ .rename = longName(60, 'a'), .max_len = 300 }, .other = .{ .rename = longName(200, 'b') } } };
};

const Holder60 = struct {
    u: Named60,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "a union key of 60 or 200 characters, escaped or chunked, leaves nothing behind it: 300 elements fit the bound" {
    const cfg = .{ .max_items = 400, .max_string_len = 256 };
    const bound = comptime wire.maxArenaSize(zerde.json, Holder60, .{}, cfg);
    // JSON: every character of the key an escape (\u0061), then a payload of 300 numbers.
    var json_input: std.ArrayList(u8) = .empty;
    defer json_input.deinit(allocator);
    try json_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..60) |_| try json_input.appendSlice(allocator, "\\u0061");
    try json_input.appendSlice(allocator, "\":[");
    for (0..300) |index| {
        if (index != 0) try json_input.append(allocator, ',');
        try json_input.append(allocator, '7');
    }
    try json_input.appendSlice(allocator, "]}}");
    const json_used = try decodeWithin(zerde.json, Holder60, bound, json_input.items, cfg);
    try std.testing.expect(json_used <= bound);
    // The 200-character name, with a payload of one byte.
    var long_input: std.ArrayList(u8) = .empty;
    defer long_input.deinit(allocator);
    try long_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..200) |_| try long_input.appendSlice(allocator, "\\u0062");
    try long_input.appendSlice(allocator, "\":7}}");
    _ = try decodeWithin(zerde.json, Holder60, bound, long_input.items, cfg);
    // A key longer than every name is no variant, and is not allocated either.
    var too_long: std.ArrayList(u8) = .empty;
    defer too_long.deinit(allocator);
    try too_long.appendSlice(allocator, "{\"u\":{\"");
    for (0..250) |_| try too_long.appendSlice(allocator, "\\u0062");
    try too_long.appendSlice(allocator, "\":7}}");
    try std.testing.expectError(error.InvalidEnumTag, decodeWithin(zerde.json, Holder60, bound, too_long.items, cfg));

    // CBOR: the key in chunks of one byte, and in two chunks, then the payload.
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f });
    for (0..60) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'a' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x99, 0x01, 0x2c });
    for (0..300) |_| try cbor_input.append(allocator, 0x07);
    const cbor_bound = comptime wire.maxArenaSize(zerde.cbor, Holder60, .{}, cfg);
    const cbor_used = try decodeWithin(zerde.cbor, Holder60, cbor_bound, cbor_input.items, cfg);
    try std.testing.expect(cbor_used <= cbor_bound);
    var split: std.ArrayList(u8) = .empty;
    defer split.deinit(allocator);
    try split.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x78, 0x78 });
    for (0..120) |_| try split.append(allocator, 'b');
    try split.appendSlice(allocator, &.{ 0x78, 0x50 });
    for (0..80) |_| try split.append(allocator, 'b');
    try split.appendSlice(allocator, &.{ 0xff, 0x07 });
    _ = try decodeWithin(zerde.cbor, Holder60, cbor_bound, split.items, cfg);
    // Too long for every name; invalid UTF-8 in a chunk is still refused.
    var bad_chunk: std.ArrayList(u8) = .empty;
    defer bad_chunk.deinit(allocator);
    try bad_chunk.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x61, 0xff, 0xff, 0x07 });
    try std.testing.expectError(error.InvalidUtf8, decodeWithin(zerde.cbor, Holder60, cbor_bound, bad_chunk.items, cfg));
    var no_end: std.ArrayList(u8) = .empty;
    defer no_end.deinit(allocator);
    try no_end.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x61, 'a' });
    try std.testing.expectError(error.UnexpectedEndOfInput, decodeWithin(zerde.cbor, Holder60, cbor_bound, no_end.items, cfg));
}

const WideNames = struct {
    first: []const u32,
    second: []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .first = .{ .rename = longName(80, 'f'), .max_len = 300 }, .second = .{ .rename = longName(70, 's'), .max_len = 20 } } };
};

test "a struct's field names, escaped or chunked, are matched without being allocated, before a 300-element payload" {
    const cfg = .{ .max_items = 400, .max_string_len = 256 };
    const bound = comptime wire.maxArenaSize(zerde.json, WideNames, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"");
    for (0..80) |_| try input.appendSlice(allocator, "\\u0066");
    try input.appendSlice(allocator, "\":[");
    for (0..300) |index| {
        if (index != 0) try input.append(allocator, ',');
        try input.append(allocator, '7');
    }
    try input.appendSlice(allocator, "],\"");
    for (0..70) |_| try input.appendSlice(allocator, "\\u0073");
    try input.appendSlice(allocator, "\":\"x\"}");
    const used = try decodeWithin(zerde.json, WideNames, bound, input.items, cfg);
    try std.testing.expect(used <= bound);
    // CBOR chunked names, a field after the long list, and an unknown long name refused.
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa2, 0x7f });
    for (0..80) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'f' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x99, 0x01, 0x2c });
    for (0..300) |_| try cbor_input.append(allocator, 0x07);
    try cbor_input.appendSlice(allocator, &.{0x7f});
    for (0..70) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 's' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x61, 'x' });
    const cbor_bound = comptime wire.maxArenaSize(zerde.cbor, WideNames, .{}, cfg);
    const cbor_used = try decodeWithin(zerde.cbor, WideNames, cbor_bound, cbor_input.items, cfg);
    try std.testing.expect(cbor_used <= cbor_bound);
    // The names are the same through the typed read, in any allocator.
    const parsed = try zerde.cbor.parseSlice(WideNames, allocator, cbor_input.items);
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqual(@as(usize, 300), parsed.first.len);
    try std.testing.expectEqualStrings("x", parsed.second);
    var unknown: std.ArrayList(u8) = .empty;
    defer unknown.deinit(allocator);
    try unknown.appendSlice(allocator, &.{ 0xa1, 0x7f });
    for (0..90) |_| try unknown.appendSlice(allocator, &.{ 0x61, 'q' });
    try unknown.appendSlice(allocator, &.{ 0xff, 0x00 });
    try std.testing.expectError(error.UnknownField, zerde.cbor.parseSlice(WideNames, allocator, unknown.items));
}

test "an enum and a bare union variant, escaped or chunked, are matched without allocating" {
    const Color = enum { red, green, blue_green_with_a_long_name };
    const Holder4 = struct {
        c: Color,
        u: union(enum) { plain, with_data: u8 },
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const json = try zerde.json.parseSlice(Holder4, allocator, "{\"c\":\"blue_green_with_a_\\u006cong_name\",\"u\":\"pl\\u0061in\"}");
    try std.testing.expectEqual(Color.blue_green_with_a_long_name, json.c);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(json.u)).plain, std.meta.activeTag(json.u));
    try std.testing.expectError(error.InvalidEnumTag, zerde.json.parseSlice(Holder4, allocator, "{\"c\":\"reddish_but_far_too_long_to_be_any_of_the_names\",\"u\":\"plain\"}"));
    const cbor = try zerde.cbor.parseSlice(Holder4, allocator, &.{ 0xa2, 0x61, 'c', 0x7f, 0x63, 'r', 'e', 'd', 0xff, 0x61, 'u', 0x65, 'p', 'l', 'a', 'i', 'n' });
    try std.testing.expectEqual(Color.red, cbor.c);
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Holder4, allocator, &.{ 0xa2, 0x61, 'c', 0x7f, 0x61, 0xff, 0xff, 0x61, 'u', 0x65, 'p', 'l', 'a', 'i', 'n' }));
}

const Tiny200 = struct {
    u: union(enum) {
        other: u8,
        pub const serde = .{ .fields = .{ .other = .{ .rename = longName(200, 'b') } } };
    },
    wide: u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .wide = .{ .rename = longName(150, 'w') } } };
};

test "a key of 200 characters needs no arena of its own: the bound of a schema with no allocation holds" {
    const bound = comptime wire.maxArenaSize(zerde.json, Tiny200, .{}, .{});
    try std.testing.expectEqual(@as(usize, 256), bound);
    var json_input: std.ArrayList(u8) = .empty;
    defer json_input.deinit(allocator);
    try json_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..200) |_| try json_input.appendSlice(allocator, "\\u0062");
    try json_input.appendSlice(allocator, "\":7},\"");
    for (0..150) |_| try json_input.appendSlice(allocator, "\\u0077");
    try json_input.appendSlice(allocator, "\":1}");
    _ = try decodeWithin(zerde.json, Tiny200, bound, json_input.items, .{});
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa2, 0x61, 'u', 0xa1, 0x7f });
    for (0..200) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'b' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x07, 0x7f });
    for (0..150) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'w' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x01 });
    _ = try decodeWithin(zerde.cbor, Tiny200, comptime wire.maxArenaSize(zerde.cbor, Tiny200, .{}, .{}), cbor_input.items, .{});
}

test "a key read without allocating is as strictly checked as one that is allocated" {
    const Short = union(enum) {
        ab: u8,
        abcd: u8,
    };
    const Holder5 = struct {
        u: Short,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // A key that does not fit the buffer is no name, though its first chunk is one.
    try std.testing.expectError(error.InvalidEnumTag, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x62, 'a', 'b', 0x65, 'c', 'd', 'e', 'f', 'g', 0xff, 0x07 }));
    const exact = try zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x62, 'a', 'b', 0x62, 'c', 'd', 0xff, 0x07 });
    try std.testing.expectEqual(@as(u8, 7), exact.u.abcd);
    // A chunk of another kind, text that is not UTF-8 in a definite key, and a key past max_string_len in escapes.
    try std.testing.expectError(error.InvalidStringChunk, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x41, 'a', 0xff, 0x07 }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x61, 0xff, 0x07 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Holder5, allocator, "{\"u\":{\"\\u0061\\u0062\\u0063\\u0064\":7}}", .{}, .{ .max_string_len = 3 }));
    const ok = try zerde.json.parseSliceWith(Holder5, allocator, "{\"u\":{\"\\u0061\\u0062\\u0063\\u0064\":7}}", .{}, .{ .max_string_len = 4 });
    try std.testing.expectEqual(@as(u8, 7), ok.u.abcd);
}

test "a key no field declares is refused as it is read, and allocates nothing" {
    const bound = comptime wire.maxArenaSize(zerde.cbor, Tiny200, .{}, .{});
    try std.testing.expectEqual(@as(usize, 256), bound);
    // Chunked, 1000 bytes: no buffer of its own, and not recorded.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.appendSlice(allocator, &.{ 0xa1, 0x7f });
    for (0..1000) |_| try chunked.appendSlice(allocator, &.{ 0x61, 'z' });
    try chunked.appendSlice(allocator, &.{ 0xff, 0x01 });
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, bound, chunked.items, .{}));
    // Definite and integer keys likewise, and a key past max_string_len keeps its own error.
    // (In an arena of 16 bytes, under the 24 a record of the key would take.)
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, 16, &.{ 0xa1, 0x63, 'z', 'z', 'z', 0x01 }, .{}));
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, 16, &.{ 0xa1, 0x05, 0x01 }, .{}));
    try std.testing.expectError(error.StringTooLong, decodeWithin(zerde.cbor, Tiny200, bound, chunked.items, .{ .max_string_len = 100 }));
    // Where members are not denied the key is checked and recorded as before: a repeated unknown key is refused.
    const Open = struct {
        a: u8,
    };
    try std.testing.expectError(error.DuplicateField, zerde.cbor.parseSlice(Open, allocator, &.{ 0xa3, 0x7f, 0x61, 'z', 0xff, 0x01, 0x7f, 0x61, 'z', 0xff, 0x02, 0x61, 'a', 0x03 }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Open, allocator, &.{ 0xa2, 0x61, 0xff, 0x01, 0x61, 'a', 0x03 }));
}

test "an escaped string ends at max_string_len, and a long key is no name, in JSON" {
    const Short = union(enum) {
        ab: u8,
        abcd: u8,
    };
    const Holder6 = struct {
        u: Short,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The run after the last escape is what takes the key over the limit.
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Holder6, allocator, "{\"u\":{\"\\u0061bcd\":7}}", .{}, .{ .max_string_len = 3 }));
    const exact = try zerde.json.parseSliceWith(Holder6, allocator, "{\"u\":{\"\\u0061bcd\":7}}", .{}, .{ .max_string_len = 4 });
    try std.testing.expectEqual(@as(u8, 7), exact.u.abcd);
    // The characters that fit are not a name when more follow: "abcd" then "e" is not "abcd".
    try std.testing.expectError(error.InvalidEnumTag, zerde.json.parseSlice(Holder6, allocator, "{\"u\":{\"ab\\u0063\\u0064\\u0065\":7}}"));
    const matched = try zerde.json.parseSlice(Holder6, allocator, "{\"u\":{\"ab\\u0063\\u0064\":7}}");
    try std.testing.expectEqual(@as(u8, 7), matched.u.abcd);
}

// ---- JSON float text: the shortest digits, laid out as ECMAScript's Number::toString (RFC 8785) -----------------------

fn expectFloatText(expected: []const u8, value: anytype) !void {
    var buffer: [zerde.json.float_text_max]u8 = undefined;
    try std.testing.expectEqualStrings(expected, zerde.json.floatText(&buffer, value));
}

test "a JSON float is written as the shortest digits that read back, in ECMAScript's layout" {
    // Decimal from 1e-6 up to 1e21, whole numbers without a point.
    try expectFloatText("0", @as(f64, 0));
    try expectFloatText("-0", @as(f64, -0.0));
    try expectFloatText("1", @as(f64, 1));
    try expectFloatText("100", @as(f64, 100));
    try expectFloatText("-1.5", @as(f64, -1.5));
    try expectFloatText("0.1", @as(f64, 0.1));
    var tenth: f64 = 0.1;
    tenth += 0.2;
    try expectFloatText("0.30000000000000004", tenth);
    try expectFloatText("123456789012345680000", @as(f64, 123456789012345678901.0));
    try expectFloatText("0.000001", @as(f64, 1e-6));
    try expectFloatText("0.0000012345", @as(f64, 1.2345e-6));
    // Scientific beyond them, with a sign on a positive exponent.
    try expectFloatText("1e+21", @as(f64, 1e21));
    try expectFloatText("1.5e+300", @as(f64, 1.5e300));
    try expectFloatText("1e-7", @as(f64, 1e-7));
    try expectFloatText("1.2345e-7", @as(f64, 1.2345e-7));
    try expectFloatText("1.7976931348623157e+308", std.math.floatMax(f64));
    try expectFloatText("-1.7976931348623157e+308", -std.math.floatMax(f64));
    try expectFloatText("5e-324", std.math.floatTrueMin(f64));
    try expectFloatText("3.4028235e+38", std.math.floatMax(f32));
    try expectFloatText("1e-45", std.math.floatTrueMin(f32));
    try expectFloatText("0.1", @as(f32, 0.1));
}

test "a JSON float round-trips exactly, and no float of any type is longer than float_text_max, or 25 bytes for f64" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buffer: [zerde.json.float_text_max]u8 = undefined;
    for (0..20_000) |_| {
        const bits = random.int(u64);
        const value: f64 = @bitCast(bits);
        if (!std.math.isFinite(value)) continue;
        const text = zerde.json.floatText(&buffer, value);
        try std.testing.expect(text.len <= 25);
        try std.testing.expectEqual(bits, @as(u64, @bitCast(try std.fmt.parseFloat(f64, text))));
        const small: f32 = @bitCast(random.int(u32));
        if (!std.math.isFinite(small)) continue;
        const small_text = zerde.json.floatText(&buffer, small);
        try std.testing.expectEqual(@as(u32, @bitCast(small)), @as(u32, @bitCast(try std.fmt.parseFloat(f32, small_text))));
    }
    // The widest types, at their extremes.
    inline for (.{ f16, f80, f128 }) |T| {
        inline for (.{ std.math.floatMax(T), -std.math.floatMax(T), std.math.floatTrueMin(T), -std.math.floatTrueMin(T), std.math.floatMin(T), -std.math.floatMin(T), std.math.floatEps(T) }) |value| {
            const text = zerde.json.floatText(&buffer, value);
            try std.testing.expect(text.len <= zerde.json.float_text_max);
            try std.testing.expectEqual(value, try std.fmt.parseFloat(T, text));
        }
    }
}

test "every JSON writer writes a float alike, and a window of min_window holds the widest float of either format" {
    const Reals = struct { a: f64, b: f64, c: f32, d: f64 };
    const value: Reals = .{ .a = -std.math.floatMax(f64), .b = std.math.floatTrueMin(f64), .c = -1.2345e-7, .d = 1e21 };
    try expectJsonText("{\"a\":-1.7976931348623157e+308,\"b\":5e-324,\"c\":-1.2345e-7,\"d\":1e+21}", value, .{}, .{});
    // The dynamic value writers and the value tree agree with the typed writer.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{});
    try writer.beginArray();
    try writer.writeFloat(1e21);
    var tenth: f64 = 0.1;
    tenth += 0.2;
    try writer.writeFloat(tenth);
    try writer.endArray();
    try writer.finish();
    try std.testing.expectEqualStrings("[1e+21,0.30000000000000004]", out.written());
    try expectWindows(zerde.json, Reals, value, .{}, .{});
    try expectWindows(zerde.cbor, Reals, value, .{}, .{});
    try expectWindows(zerde.cbor, Reals, value, .{}, .{ .deterministic = true });
    // Floats in an array are not covered by a field's room: each reserves its own.
    const Series = struct { xs: []const f64 };
    const series: Series = .{ .xs = &.{ -std.math.floatMax(f64), 1.5, std.math.floatTrueMin(f64), 1e21, -1.2345e-7, 100 } };
    try expectWindows(zerde.json, Series, series, .{}, .{});
    try expectWindows(zerde.cbor, Series, series, .{}, .{});
    // One window size for both formats: a float no longer sets it.
    try std.testing.expectEqual(zerde.resumable.Writer(zerde.json, Reals, .{}, .{}).min_window, zerde.resumable.Writer(zerde.cbor, Reals, .{}, .{}).min_window);
    try std.testing.expectEqual(zerde.typed.atomic_room + 6 * 1 + 7, zerde.resumable.Writer(zerde.json, Reals, .{}, .{}).min_window);
}

// ---- strict CBOR read in chunks, resumably ---------------------------------------------------------------------

const chunk_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 256 };

/// The value `input` reads as when it arrives in pieces cut at `cuts` (ascending offsets), from an arena.
fn readInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) !T {
    var decoder = zerde.resumable.Decoder(T, serde_cfg, read_cfg).init(.{}, arena);
    var start: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[start..cut]);
        start = cut;
    }
    _ = try decoder.feed(input[start..]);
    return decoder.finish();
}

/// The deterministic CBOR of `value`, owned by the caller.
fn deterministicBytes(comptime T: type, comptime serde_cfg: anytype, value: T) ![]u8 {
    var out = try writeCbor(value, serde_cfg, .{ .deterministic = true });
    return out.toOwnedSlice();
}

/// What a resumable read gives of the encoding of `value` is what the whole-input strict read gives, which is `value`, for
/// the input cut at every offset, at every pair of offsets (a head and a string cut in two places), and in pieces of
/// every size from 1 to 17 bytes.
fn expectChunked(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, value: T) !void {
    const input = try deterministicBytes(T, serde_cfg, value);
    defer allocator.free(input);
    const whole = try zerde.cbor.parseSliceWith(T, allocator, input, serde_cfg, read_cfg);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(value, whole);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        const got = try readInChunks(T, serde_cfg, read_cfg, arena, input, &.{cut});
        try std.testing.expectEqualDeep(whole, got);
        const again = try deterministicBytes(T, serde_cfg, got);
        defer allocator.free(again);
        try std.testing.expectEqualSlices(u8, input, again);
    }
    if (input.len <= 160) {
        for (0..input.len + 1) |first| {
            for (first..input.len + 1) |second| {
                _ = arena_state.reset(.retain_capacity);
                const got = try readInChunks(T, serde_cfg, read_cfg, arena, input, &.{ first, second });
                try std.testing.expectEqualDeep(whole, got);
            }
        }
    }
    var size: usize = 1;
    while (size <= 17) : (size += 1) {
        _ = arena_state.reset(.retain_capacity);
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(allocator);
        var at = size;
        while (at < input.len) : (at += size) try cuts.append(allocator, at);
        const got = try readInChunks(T, serde_cfg, read_cfg, arena, input, cuts.items);
        try std.testing.expectEqualDeep(whole, got);
    }
}

test "a resumable read gives the value of the whole strict read, for every way the input is cut" {
    try expectChunked(WireMsg, .{}, chunk_read, sampleMsg());
    try expectChunked(WireMsg, .{}, chunk_read, .{ .id = .{ 0, 0, 0, 0 }, .effects = &.{}, .grid = &.{}, .pair = .{ 0, 65535 } });
}

/// A struct of one field `d` of type `Inner`, read with no unknown member.
fn OneFieldOf(comptime Inner: type) type {
    return struct {
        d: Inner,
        pub const serde = .{ .deny_unknown_fields = true };
    };
}

const DeepLeaf = struct {
    a_field_name_longer_than_any_other: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

/// `DeepLeaf` inside `levels` structs.
fn DeepOf(comptime levels: usize) type {
    return if (levels == 0) DeepLeaf else OneFieldOf(DeepOf(levels - 1));
}

test "a resumable read sizes its key buffer and frames over the whole type, however deep the longest name is" {
    // Seventeen structs, the longest name in the innermost.
    const D0 = DeepOf(16);
    try expectChunked(D0, .{}, chunk_read, std.mem.zeroes(D0));
}

const ChunkInner = struct {
    a: u8,
    b: ?[]const u8 = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .optional = .absent } } };
};

const ChunkKind = enum { alpha, beta, gamma_long_name };
const ChunkLevel = enum(u8) { low = 1, high = 200 };

const ChunkChoice = union(enum) {
    bare,
    num: u32,
    text: []const u8,
    inner: ChunkInner,
    list: []const u16,
    pub const serde = .{ .deny_unknown_fields = true };
};

const ChunkInts = union(enum) {
    zero,
    one: u8,
    two: []const u8,
    three: ChunkInner,
    pub const serde = .{ .fields = .{ .zero = .{ .key = 0 }, .one = .{ .key = 1 }, .two = .{ .key = 2 }, .three = .{ .key = 300 } } };
};

const ChunkMeta = struct {
    name: []const u8,
    kind: ChunkKind,
    level: ChunkLevel,
    ratio: f64,
    small: f32,
    flag: bool,
    count: i64,
    digest: [8]u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    opt_raw: ?zerde.cbor.Raw = null,
    maybe: ?ChunkInner = null,
    labels: zerde.SortedMap(u32) = .{ .entries = &.{} },
    choices: []const ChunkChoice,
    ints: []const ChunkInts,
    nested: []const []const ChunkInner,
    fixed: [3]ChunkInner,
    boxed: *const ChunkInner,
    pub const serde = .{ .deny_unknown_fields = true, .enum_repr = .name, .fields = .{
        .name = .{ .min_len = 1, .max_len = 40 },
        .level = .{},
        .raw = .{ .max_len = 60 },
        .opt_raw = .{ .max_len = 60, .optional = .absent },
        .maybe = .{ .optional = .absent },
        .labels = .{ .max_len = 8 },
        .choices = .{ .max_len = 8 },
        .nested = .{ .max_len = 4, .elem = .{ .max_len = 4 } },
        .count = .{ .min = -1000, .max = 1000 },
    } };
};

const chunk_choices = [_]ChunkChoice{ .bare, .{ .num = 70000 }, .{ .text = "a longer text than a head holds, over twenty-four bytes" }, .{ .inner = .{ .a = 1, .b = "bee" } }, .{ .list = &.{ 1, 300, 70 } } };
const chunk_ints = [_]ChunkInts{ .zero, .{ .one = 9 }, .{ .two = "ii" }, .{ .three = .{ .a = 3 } } };
const chunk_row = [_]ChunkInner{ .{ .a = 1 }, .{ .a = 2, .b = "x" } };
const chunk_nested = [_][]const ChunkInner{ &chunk_row, &.{}, &chunk_row };
const chunk_entries = [_]zerde.SortedMap(u32).Entry{
    .{ .key = "b", .value = 2 },
    .{ .key = "cc", .value = 70000 },
    .{ .key = "aaa", .value = 0 },
};

fn sampleChunkMeta() ChunkMeta {
    return .{
        .name = "chunked meta",
        .kind = .gamma_long_name,
        .level = .high,
        .ratio = 0.1,
        .small = 2.5,
        .flag = true,
        .count = -300,
        .digest = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
        .blob = .{ .bytes = "a byte string of more than twenty-four bytes" },
        // {"a": 1, "c": {"x": h'0102'}, "bb": [1, 2, 3]}
        .raw = .{ .bytes = &.{ 0xa3, 0x61, 'a', 0x01, 0x61, 'c', 0xa1, 0x61, 'x', 0x42, 0x01, 0x02, 0x62, 'b', 'b', 0x83, 0x01, 0x02, 0x03 } },
        .opt_raw = .{ .bytes = &.{ 0x82, 0xf9, 0x3e, 0x00, 0x20 } },
        .maybe = .{ .a = 7, .b = "present" },
        .labels = .{ .entries = &chunk_entries },
        .choices = &chunk_choices,
        .ints = &chunk_ints,
        .nested = &chunk_nested,
        .fixed = .{ .{ .a = 1 }, .{ .a = 2, .b = "two" }, .{ .a = 3 } },
        .boxed = &.{ .a = 4, .b = "boxed" },
    };
}

test "a resumable read of every kind of field gives the whole read's value, for every way the input is cut" {
    var value = sampleChunkMeta();
    try expectChunked(ChunkMeta, .{}, chunk_read, value);
    // The optional fields absent, a sorted map empty.
    value.opt_raw = null;
    value.maybe = null;
    value.labels = .{ .entries = &.{} };
    try expectChunked(ChunkMeta, .{}, chunk_read, value);
}

/// The result of a read, as a value or as its error, to compare the two reads.
fn Outcome(comptime T: type) type {
    return union(enum) { value: T, err: anyerror };
}

fn wholeOutcome(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8) Outcome(T) {
    const value = zerde.cbor.parseSliceWith(T, arena, input, serde_cfg, read_cfg) catch |err| return .{ .err = err };
    return .{ .value = value };
}

fn chunkedOutcome(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) Outcome(T) {
    const value = readInChunks(T, serde_cfg, read_cfg, arena, input, cuts) catch |err| return .{ .err = err };
    return .{ .value = value };
}

const MutationTally = struct { reads: usize = 0, refused: usize = 0, key_shape: usize = 0 };

/// Every input that differs from `input` in one byte (set to each of `changes`) reads in pieces as it reads whole: the same
/// value or the same error, for the input cut at a few offsets. The one difference allowed is the documented one: a key of a
/// struct that is neither text nor an integer is refused as `UnknownField` where it is met (`typed_resume.zig`), where the
/// whole read reads the key first and so may find it malformed; those are counted in `key_shape`.
fn expectSameOnMutations(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, input: []const u8) !MutationTally {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mutable = try allocator.dupe(u8, input);
    defer allocator.free(mutable);
    var tally: MutationTally = .{};
    const changes = [_]u8{ 0x00, 0x01, 0x18, 0x1f, 0x20, 0x61, 0x7f, 0x80, 0xa0, 0xc0, 0xf4, 0xf6, 0xf9, 0xff };
    for (0..input.len) |at| {
        for (changes) |change| {
            if (change == input[at]) continue;
            mutable[at] = change;
            defer mutable[at] = input[at];
            _ = arena_state.reset(.retain_capacity);
            const whole = wholeOutcome(T, serde_cfg, read_cfg, arena, mutable);
            if (whole == .err) tally.refused += 1;
            // Cuts at a few offsets around the changed byte and at both ends.
            for ([_]usize{ 0, 1, at, at + 1, mutable.len / 2, mutable.len }) |cut| {
                if (cut > mutable.len) continue;
                tally.reads += 1;
                const got = chunkedOutcome(T, serde_cfg, read_cfg, arena, mutable, &.{cut});
                switch (whole) {
                    .value => |value| {
                        if (got != .value) {
                            std.debug.print("byte {d} to {x:0>2}, cut {d}: whole read a value, chunks gave {s}\n", .{ at, change, cut, @errorName(got.err) });
                            return error.TestUnexpectedResult;
                        }
                        try std.testing.expectEqualDeep(value, got.value);
                    },
                    .err => |err| {
                        if (got == .err and got.err == err) continue;
                        if (got == .err and got.err == error.UnknownField) {
                            tally.key_shape += 1;
                            continue;
                        }
                        std.debug.print("byte {d} to {x:0>2}, cut {d}: whole gave {s}, chunks gave {s}\n{x}\n", .{ at, change, cut, @errorName(err), if (got == .err) @errorName(got.err) else "a value", mutable });
                        return error.TestUnexpectedResult;
                    },
                }
            }
        }
    }
    return tally;
}

test "mutated inputs read in pieces as they read whole: the same value, or the same error" {
    const msg = try deterministicBytes(WireMsg, .{}, sampleMsg());
    defer allocator.free(msg);
    const msg_tally = try expectSameOnMutations(WireMsg, .{}, chunk_read, msg);
    try std.testing.expect(msg_tally.refused > msg.len);
    try std.testing.expect(msg_tally.key_shape * 20 < msg_tally.reads);
    const meta = try deterministicBytes(ChunkMeta, .{}, sampleChunkMeta());
    defer allocator.free(meta);
    const meta_tally = try expectSameOnMutations(ChunkMeta, .{}, chunk_read, meta);
    try std.testing.expect(meta_tally.refused > meta.len);
    try std.testing.expect(meta_tally.key_shape * 20 < meta_tally.reads);
}

/// A resumable decode into the wire layout, in a region of exactly `resumableRegionSizes`, gives `expected` when the input is cut
/// at every offset; returns the bytes of the region it used.
fn expectWireChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: T) !usize {
    const sizes = comptime wire.resumableRegionSizes(T, serde_cfg, read_cfg);
    try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
    const input = try deterministicBytes(T, serde_cfg, expected);
    defer allocator.free(input);
    var region: Region = .{};
    var used: usize = 0;
    for (0..input.len + 1) |cut| {
        var decoder: wire.Resumable(T, serde_cfg, read_cfg) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        const early = try decoder.feed(input[0..cut]);
        try std.testing.expectEqual(cut == input.len, early);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expect(decoded.used <= sizes.output);
        used = decoded.used;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const back = try wire.fromWire(T, null, arena_state.allocator(), region.memory(), decoded.value);
        try std.testing.expectEqualDeep(expected, back);
    }
    return used;
}

test "a resumable decode into the wire layout is the value of the whole decode, in a region of exactly its bound" {
    const used = try expectWireChunks(WireMsg, .{}, chunk_read, sampleMsg());
    try std.testing.expect(used > 0);
    // Every string and list at its bound: the most the config lets the schema take.
    const long_put: WireEffect = .{ .put = .{ .key = .{ .bytes = "kkkkkkkk" }, .kind = "tttttttttttttttt", .revision = std.math.maxInt(u64), .meta = "mmmmmmmmmmmmmmmm", .note = .{ .bytes = "nnnnnnnn" }, .level = .high, .ratio = 1.5, .flag = true } };
    const effects = [_]WireEffect{ long_put, long_put, long_put, long_put };
    const row = [_]u16{ 1, 2, 3, 4 };
    const grid = [_][]const u16{ &row, &row, &row };
    const biggest: WireMsg = .{ .id = .{ 255, 255, 255, 255 }, .effects = &effects, .grid = &grid, .pair = .{ 1, 2 }, .first = long_put };
    const biggest_used = try expectWireChunks(WireMsg, .{}, chunk_read, biggest);
    try std.testing.expect(biggest_used <= wire.resumableRegionSizes(WireMsg, .{}, chunk_read).output);
    // A region one byte short of what this input takes is refused, and nothing is written past it.
    const input = try deterministicBytes(WireMsg, .{}, biggest);
    defer allocator.free(input);
    var region: Region = .{};
    var decoder: wire.Resumable(WireMsg, .{}, chunk_read) = undefined;
    decoder.init(region.bytes[0 .. biggest_used - 1], region.base());
    try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
    // The input of a whole-input decode is in the region; the resumable decode keeps none of it.
    try std.testing.expect(wire.resumableRegionSizes(WireMsg, .{}, chunk_read).output < wire.regionSizes(zerde.cbor, WireMsg, .{}, chunk_read).output + 4096);
}

/// `ChunkMeta` without the pointer, which has no wire layout.
const ChunkWire = struct {
    name: []const u8,
    kind: ChunkKind,
    level: ChunkLevel,
    ratio: f64,
    small: f32,
    flag: bool,
    count: i64,
    digest: [8]u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    opt_raw: ?zerde.cbor.Raw = null,
    maybe: ?ChunkInner = null,
    labels: zerde.SortedMap(u32) = .{ .entries = &.{} },
    choices: []const ChunkChoice,
    ints: []const ChunkInts,
    nested: []const []const ChunkInner,
    fixed: [3]ChunkInner,
    pub const serde = ChunkMeta.serde;
};

test "a resumable decode into the wire layout holds a Raw, a sorted map and its keys in the bound of the region" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 200, .max_input_bytes = 4096 };
    const meta = sampleChunkMeta();
    var value: ChunkWire = undefined;
    inline for (@typeInfo(ChunkWire).@"struct".field_names) |name| @field(value, name) = @field(meta, name);
    const used = try expectWireChunks(ChunkWire, .{}, read, value);
    try std.testing.expect(used > value.raw.bytes.len);
    // The Raw and the keys are charged: without a bound for the Raw's string the type has none, and the bound follows the config.
    const sizes = comptime wire.resumableRegionSizes(ChunkWire, .{}, read);
    const lenient = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 200, .max_input_bytes = 1024 };
    try std.testing.expect(wire.resumableRegionSizes(ChunkWire, .{}, lenient).output <= sizes.output);
    try std.testing.expect(sizes.output > wire.regionSizes(zerde.cbor, ChunkWire, .{}, read).output);
}

/// `input` is refused with `expected` by the whole strict read and by the resumable read for the input cut at every offset.
fn expectRefusedInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: anyerror, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = wholeOutcome(T, serde_cfg, read_cfg, arena, input);
    if (whole != .err or whole.err != expected) {
        std.debug.print("whole read: {s}, expected {s}\n", .{ if (whole == .err) @errorName(whole.err) else "a value", @errorName(expected) });
        return error.TestUnexpectedResult;
    }
    for (0..input.len + 1) |cut| {
        const got = chunkedOutcome(T, serde_cfg, read_cfg, arena, input, &.{cut});
        if (got != .err or got.err != expected) {
            std.debug.print("cut {d}: chunks gave {s}, expected {s}\n", .{ cut, if (got == .err) @errorName(got.err) else "a value", @errorName(expected) });
            return error.TestUnexpectedResult;
        }
    }
}

const ChunkStrict = struct {
    a: u8,
    b: ?[]const u8 = null,
    c: []const u8,
    d: ChunkKind,
    e: [2]u8,
    f: ?ChunkInner = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .a = .{ .min = 1, .max = 200 },
        .b = .{ .optional = .absent, .max_len = 4 },
        .c = .{ .min_len = 1, .max_len = 6 },
        .f = .{ .optional = .absent },
    } };
};

test "a resumable read refuses what the strict read refuses, with the same error, however the input is cut" {
    const valid = [_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try readInChunks(ChunkStrict, .{}, chunk_read, arena, &valid, &.{ 3, 9 });
    try std.testing.expectEqual(@as(u8, 5), ok.a);
    try std.testing.expectEqualStrings("hi", ok.c);
    try std.testing.expectEqual(ChunkKind.alpha, ok.d);
    try std.testing.expectEqual([2]u8{ 1, 2 }, ok.e);
    try std.testing.expect(ok.b == null and ok.f == null);

    const head = [_]u8{ 0xa4, 0x61, 'a' };
    const c_d_e = [_]u8{ 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 };
    const Case = struct { err: anyerror, input: []const u8 };
    const cases = [_]Case{
        .{ .err = error.NonDeterministicEncoding, .input = &(head ++ [_]u8{ 0x18, 0x05 } ++ c_d_e) }, // a head longer than it needs to be
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa4, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'a', 0x05, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // keys out of order
        .{ .err = error.DuplicateField, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'a', 0x06, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // a key twice
        .{ .err = error.UnknownField, .input = &(valid ++ [_]u8{ 0x61, 'z', 0x01 }) }, // not counted in the head, so see below
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02, 0x61, 'z', 0x01 } }, // a key no field has
        .{ .err = error.MissingField, .input = &[_]u8{ 0xa3, 0x61, 'a', 0x05, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // c is required
        .{ .err = error.UnexpectedTag, .input = &(head ++ [_]u8{ 0xc1, 0x05 } ++ c_d_e) },
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x7f, 0x62, 'h', 'i', 0xff, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // an indefinite string
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 0xff, 0xff, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        .{ .err = error.ValueOutOfRange, .input = &(head ++ [_]u8{0x00} ++ c_d_e) }, // below min
        .{ .err = error.ValueOutOfRange, .input = &(head ++ [_]u8{ 0x18, 0xc9 } ++ c_d_e) }, // above max
        .{ .err = error.IntegerOverflow, .input = &(head ++ [_]u8{ 0x19, 0x03, 0xe8 } ++ c_d_e) }, // does not fit u8
        .{ .err = error.UnexpectedType, .input = &(head ++ [_]u8{ 0x61, 'x' } ++ c_d_e) }, // text for an integer
        .{ .err = error.UnexpectedType, .input = &(head ++ [_]u8{ 0xf9, 0x3c, 0x00 } ++ c_d_e) }, // a float for an integer
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x67, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // over max_len
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x60, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // under min_len
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x64, 'z', 'e', 't', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        .{ .err = error.LengthMismatch, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x41, 0x01 } }, // a byte array of the wrong length
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'b', 0xf6, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // null where only absence is allowed
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'b', 0x65, 'a', 'b', 'c', 'd', 'e', 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // an optional's text over max_len
        .{ .err = error.UnexpectedType, .input = &[_]u8{0x05} }, // not a map
        .{ .err = error.TrailingCharacters, .input = &(valid ++ [_]u8{0x00}) },
        .{ .err = error.UnexpectedEndOfInput, .input = &.{} },
        .{ .err = error.UnexpectedEndOfInput, .input = valid[0 .. valid.len - 1] },
        .{ .err = error.UnexpectedEndOfInput, .input = &[_]u8{ 0xa4, 0x61, 'a' } },
    };
    for (cases, 0..) |case, number| {
        // The fourth case has the map's head of four entries and a fifth: after the four, the value is complete and the rest is trailing.
        const expected = if (number == 3) error.TrailingCharacters else case.err;
        expectRefusedInChunks(ChunkStrict, .{}, chunk_read, expected, case.input) catch |err| {
            std.debug.print("case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read keeps to the limits of the config across chunks" {
    const Nested = struct {
        v: []const []const u16,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // {"v": [[1, 2], [3]]}: the heads are the map, its key, the array, two arrays inside it and three numbers: eight items, three containers deep.
    const nested = [_]u8{ 0xa1, 0x61, 'v', 0x82, 0x82, 0x01, 0x02, 0x81, 0x03 };
    const items_ok = .{ .mode = zerde.cbor.Mode.strict, .max_items = 8 };
    const items_short = .{ .mode = zerde.cbor.Mode.strict, .max_items = 7 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try readInChunks(Nested, .{}, items_ok, arena, &nested, &.{4});
    try expectRefusedInChunks(Nested, .{}, items_short, error.TooManyItems, &nested);
    // The count is of the whole stream, not of each chunk.
    var one_by_one: std.ArrayList(usize) = .empty;
    defer one_by_one.deinit(allocator);
    for (1..nested.len) |cut| try one_by_one.append(allocator, cut);
    try std.testing.expectError(error.TooManyItems, readInChunks(Nested, .{}, items_short, arena, &nested, one_by_one.items));
    // Depth: the map, the array and the arrays inside it are three containers.
    _ = try readInChunks(Nested, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_depth = 3 }, arena, &nested, &.{5});
    try expectRefusedInChunks(Nested, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_depth = 2 }, error.CborNestingTooDeep, &nested);

    // A string over max_string_len, and over a field's own max_len, which says which.
    const Texts = struct {
        plain: []const u8,
        capped: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .capped = .{ .max_len = 2 } } };
    };
    // Keys of a map are in order of their encoded form: "plain" (5) before "capped" (6).
    const texts = [_]u8{ 0xa2, 0x65, 'p', 'l', 'a', 'i', 'n', 0x64, 'a', 'b', 'c', 'd', 0x66, 'c', 'a', 'p', 'p', 'e', 'd', 0x60 };
    try expectRefusedInChunks(Texts, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 3 }, error.StringTooLong, &texts);
    const capped_long = [_]u8{ 0xa2, 0x65, 'p', 'l', 'a', 'i', 'n', 0x60, 0x66, 'c', 'a', 'p', 'p', 'e', 'd', 0x63, 'a', 'b', 'c' };
    try expectRefusedInChunks(Texts, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8 }, error.LengthOutOfBounds, &capped_long);
    // max_len under max_string_len is the field's error; over it, the config's.
    try expectRefusedInChunks(Texts, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 2 }, error.StringTooLong, &capped_long);

    // The stream is bounded by max_input_bytes whatever the chunks are, and exactly that much is accepted.
    const Scalar = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const scalar = [_]u8{ 0xa1, 0x61, 'n', 0x05 };
    _ = try readInChunks(Scalar, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_input_bytes = scalar.len }, arena, &scalar, &.{ 1, 2, 3 });
    try std.testing.expectError(error.InputTooLarge, readInChunks(Scalar, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_input_bytes = scalar.len - 1 }, arena, &scalar, &.{ 1, 2, 3 }));
    var decoder = zerde.resumable.Decoder(Scalar, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_input_bytes = scalar.len }).init(.{}, arena);
    try std.testing.expect(!(try decoder.feed(scalar[0..3])));
    try std.testing.expectError(error.InputTooLarge, decoder.feed(&[_]u8{ 0x05, 0x00 }));
    // A container that claims more than the stream may still hold is refused at its head, as the whole read refuses one that
    // claims more than the input has.
    try std.testing.expectError(error.UnexpectedEndOfInput, readInChunks(Nested, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_input_bytes = nested.len - 1 }, arena, &nested, one_by_one.items));
}

test "a resumable read refuses a length the stream cannot hold before it allocates for it" {
    const Big = struct {
        list: []const u64,
        text: []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // A list of a million items, and a string of a million bytes, in a stream that may be 4 KiB.
    const list_claim = [_]u8{ 0xa1, 0x64, 'l', 'i', 's', 't', 0x9a, 0x00, 0x0f, 0x42, 0x40 };
    const small = .{ .mode = zerde.cbor.Mode.strict, .max_input_bytes = 4096 };
    const text_claim = [_]u8{ 0xa1, 0x64, 't', 'e', 'x', 't', 0x7a, 0x00, 0x0f, 0x42, 0x40 };
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for ([_][]const u8{ &list_claim, &text_claim }) |input| {
        for (0..input.len + 1) |cut| {
            const got = chunkedOutcome(Big, .{}, small, failing.allocator(), input, &.{cut});
            try std.testing.expect(got == .err);
            // Not "out of memory": the claim is refused first, with what the whole-input read says of it.
            try std.testing.expectEqual(error.UnexpectedEndOfInput, got.err);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);

    // A bound of the field is checked before the allocation too, and a Raw holds no more than its bound, whatever it says it is.
    const Held = struct {
        text: []const u8,
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .text = .{ .max_len = 8 }, .raw = .{ .max_len = 64 } } };
    };
    const claim_over_bound = [_]u8{ 0xa1, 0x64, 't', 'e', 'x', 't', 0x78, 0xff };
    var backing = std.heap.ArenaAllocator.init(allocator);
    defer backing.deinit();
    var counting = std.testing.FailingAllocator.init(backing.allocator(), .{});
    for (0..claim_over_bound.len + 1) |cut| {
        const got = chunkedOutcome(Held, .{}, .{ .mode = zerde.cbor.Mode.strict }, counting.allocator(), &claim_over_bound, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
    // A Raw of 4000 bytes (an array of zeros) is refused when it passes 64, having held at most a little more than that.
    var big_raw: std.ArrayList(u8) = .empty;
    defer big_raw.deinit(allocator);
    try big_raw.appendSlice(allocator, &.{ 0xa2, 0x63, 'r', 'a', 'w', 0x99, 0x0f, 0xa0 });
    try big_raw.appendNTimes(allocator, 0x00, 4000);
    counting = std.testing.FailingAllocator.init(backing.allocator(), .{});
    for ([_]usize{ 0, 8, 100, 2000 }) |cut| {
        const got = chunkedOutcome(Held, .{}, .{ .mode = zerde.cbor.Mode.strict }, counting.allocator(), big_raw.items, &.{cut});
        try std.testing.expect(got == .err);
    }
    try std.testing.expect(counting.allocated_bytes < 4 * 4 * 200);
}

test "a resumable read honours trusted_text and refuse_non_finite as the whole read does" {
    const Holder = struct {
        t: []const u8,
        raw: zerde.cbor.Raw,
        f: f64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    // Keys in encoded order: "f", "t", "raw".
    const bad_text = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x62, 0xff, 0xff, 0x63, 'r', 'a', 'w', 0x01 };
    const bad_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x62, 0xff, 0xff };
    const nan_field = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x7e, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x01 };
    const nan_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0xf9, 0x7e, 0x00 };
    try expectRefusedInChunks(Holder, .{}, strict, error.InvalidUtf8, &bad_text);
    try expectRefusedInChunks(Holder, .{}, strict, error.InvalidUtf8, &bad_raw);
    const trusted = .{ .mode = zerde.cbor.Mode.strict, .trusted_text = true };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ &bad_text, &bad_raw }) |input| {
        const whole = try zerde.cbor.parseSliceWith(Holder, arena, input, .{}, trusted);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, trusted, arena, input, &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
    // A float that is not finite is a value by default, and refused when the config says so, in a field and inside a Raw.
    for ([_][]const u8{ &nan_field, &nan_raw }) |input| {
        try expectRefusedInChunks(Holder, .{}, .{ .mode = zerde.cbor.Mode.strict, .refuse_non_finite = true }, error.NonFiniteFloat, input);
        const whole = try zerde.cbor.parseSliceWith(Holder, arena, input, .{}, strict);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, strict, arena, input, &.{cut});
            // A NaN is not equal to itself, so the parts are compared.
            try std.testing.expectEqual(std.math.isNan(whole.f), std.math.isNan(got.f));
            try std.testing.expectEqualStrings(whole.t, got.t);
            try std.testing.expectEqualSlices(u8, whole.raw.bytes, got.raw.bytes);
        }
    }
}

const ChunkKeyed = struct {
    a: ?u8 = null,
    b: ??u8 = null,
    c: u8,
    d: ?u16,
    e: ?[]const u8 = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .a = .{ .key = 1, .optional = .absent },
        .b = .{ .key = 2 },
        .c = .{ .key = 3 },
        .d = .{ .key = -4, .optional = .nullable },
        .e = .{ .key = 5 },
    } };
};

test "a resumable read of integer keys, absent, null and nested optionals is the whole read's, for every cut" {
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .c = 1, .d = null });
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .a = 7, .b = @as(?u8, null), .c = 1, .d = 300, .e = "tail text over twenty-four bytes long" });
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .a = 7, .b = @as(?u8, 9), .c = 255, .d = 65535, .e = null });
    // `d` is nullable: it must be present, and a read with no key for it says so.
    try expectRefusedInChunks(ChunkKeyed, .{}, chunk_read, error.MissingField, &[_]u8{ 0xa1, 0x03, 0x01 });
    // `a` is absent-only: a null is refused, where `e` takes it.
    try expectRefusedInChunks(ChunkKeyed, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa3, 0x01, 0xf6, 0x03, 0x01, 0x23, 0x00 });
}

test "a fixed array of owning elements frees the elements it read when a later one is refused" {
    const Pair = struct {
        v: [2][]const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // {"v": ["a", h'ffff']}: the second element is not text, after the first was copied. The testing allocator reports a leak.
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x82, 0x61, 'a', 0x42, 0xff, 0xff }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x82, 0x61, 'a', 0x62, 0xff, 0xff }));
    try std.testing.expectError(error.UnexpectedToken, zerde.json.parseSlice(Pair, allocator, "{\"v\":[\"a\",1]}"));
    // An array that is too long for the type, which is found after the elements.
    try std.testing.expectError(error.LengthMismatch, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x83, 0x61, 'a', 0x61, 'b', 0x61, 'c' }));
}

const Wrapped = struct {
    inner: ?*const *const Wrapped = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .inner = .{ .optional = .absent } } };
};

test "a resumable read of a type that wraps each container in an optional and two pointers has room for it at the deepest nesting" {
    // Each level is an absent-only optional field, an optional, and two pointers around the struct that is the container: five
    // frames a level, which the state is sized for from the type, and the nesting is that of max_depth.
    inline for (.{ 1, 2, 5, 9 }) |depth| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        for (0..depth - 1) |_| try input.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r' });
        try input.append(allocator, 0xa0);
        const read = .{ .mode = zerde.cbor.Mode.strict, .max_depth = depth };
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for ([_]usize{ 0, input.items.len / 2, input.items.len - 1 }) |cut| {
            const got = try readInChunks(Wrapped, .{}, read, arena, input.items, &.{cut});
            const again = try deterministicBytes(Wrapped, .{}, got);
            defer allocator.free(again);
            try std.testing.expectEqualSlices(u8, input.items, again);
        }
        // One more is too deep, as it is for the whole read.
        try input.insertSlice(allocator, 0, &.{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r' });
        try expectRefusedInChunks(Wrapped, .{}, read, error.CborNestingTooDeep, input.items);
    }
}

/// The value `input` reads as in pieces, for every cut, which must be `expected`.
fn expectValueInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: T, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        const got = try readInChunks(T, serde_cfg, read_cfg, arena, input, &.{cut});
        try std.testing.expectEqualDeep(expected, got);
    }
}

test "a resumable read of unions reads each form, and refuses the others as the whole read does" {
    // Bare name, and a map of one entry; a variant with a payload cannot be a bare name, nor one without a map entry.
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .bare, &[_]u8{ 0x64, 'b', 'a', 'r', 'e' });
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .{ .num = 5 }, &[_]u8{ 0xa1, 0x63, 'n', 'u', 'm', 0x05 });
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .{ .inner = .{ .a = 3 } }, &[_]u8{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r', 0xa1, 0x61, 'a', 0x03 });
    const choice_errors = [_]struct { err: anyerror, input: []const u8 }{
        .{ .err = error.LengthMismatch, .input = &[_]u8{0xa0} }, // a map of no entry
        .{ .err = error.LengthMismatch, .input = &[_]u8{ 0xa2, 0x63, 'n', 'u', 'm', 0x05, 0x64, 't', 'e', 'x', 't', 0x61, 'x' } }, // two
        .{ .err = error.UnexpectedType, .input = &[_]u8{0x05} }, // a number where no variant has an integer key
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa1, 0x80, 0x00 } }, // a key that is not text or an integer
        .{ .err = error.UnexpectedType, .input = &[_]u8{0xf5} },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x63, 'z', 'z', 'z', 0x00 } }, // no variant of that name
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0x63, 'n', 'u', 'm' } }, // a variant with a payload, as a bare name
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x64, 'b', 'a', 'r', 'e', 0x00 } }, // one without, as a map entry
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x62, 0xff, 0xff } },
        .{ .err = error.UnexpectedEndOfInput, .input = &[_]u8{ 0xa1, 0x63, 'n', 'u' } },
    };
    for (choice_errors, 0..) |case, number| {
        expectRefusedInChunks(ChunkChoice, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("choice case {d}\n", .{number});
            return err;
        };
    }
    // Variants keyed by integers have no text name at all, so any text is longer than every name.
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .zero, &[_]u8{0x00});
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .{ .one = 9 }, &[_]u8{ 0xa1, 0x01, 0x09 });
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .{ .three = .{ .a = 3 } }, &[_]u8{ 0xa1, 0x19, 0x01, 0x2c, 0xa1, 0x61, 'a', 0x03 });
    const ints_errors = [_]struct { err: anyerror, input: []const u8 }{
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x61, 0xc3 } }, // a text longer than any name, whose last sequence is cut
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x62, 0xff, 0x41 } },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0x62, 0xc3, 0xa9 } },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{0x01} }, // a variant with a payload, as a bare integer
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x07, 0x00 } },
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa1, 0xf9, 0x3c, 0x00, 0x00 } },
    };
    for (ints_errors, 0..) |case, number| {
        expectRefusedInChunks(ChunkInts, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("ints case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read of enums takes the name of an enum written as its name, and the number of one written as its number" {
    const ByNumber = struct {
        l: ChunkLevel,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const ByName = struct {
        k: ChunkKind,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const integers = .{ .enum_repr = .integer };
    try expectValueInChunks(ByNumber, integers, chunk_read, .{ .l = .low }, &[_]u8{ 0xa1, 0x61, 'l', 0x01 });
    try expectValueInChunks(ByName, .{}, chunk_read, .{ .k = .beta }, &[_]u8{ 0xa1, 0x61, 'k', 0x64, 'b', 'e', 't', 'a' });
    try expectValueInChunks(ByName, .{}, chunk_read, .{ .k = .gamma_long_name }, &[_]u8{ 0xa1, 0x61, 'k', 0x6f, 'g', 'a', 'm', 'm', 'a', '_', 'l', 'o', 'n', 'g', '_', 'n', 'a', 'm', 'e' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'k', 0x01 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0x63, 'l', 'o', 'w' });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'l', 0x05 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'l', 0x19, 0x01, 0x2c });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0xf9, 0x3c, 0x00 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0xf5 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'k', 0x64, 'z', 'e', 't', 'a' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'k', 0x78, 0x1e, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', 'a', 'b', 'c', 'd' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'k', 0x09 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'k', 0x41, 0x00 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidUtf8, &[_]u8{ 0xa1, 0x61, 'k', 0x62, 0xc3, 0x28 });
}

test "a resumable read keys a struct by its encoded key, and orders a key that is none of its fields as the whole read does" {
    const input = [_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02, 0x61, 'f' };
    // A tag, a text where bytes are due and bytes where text is due.
    const Case = struct { err: anyerror, input: []const u8 };
    const cases = [_]Case{
        .{ .err = error.UnexpectedTag, .input = &(input ++ [_]u8{ 0xc1, 0xa0 }) }, // before the value of an optional
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x62, 'a', 'b' } },
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x42, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        // A key that no field has: its place among the keys decides the error.
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa1, 0x01, 0x05 } }, // first
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x61, '0', 0x05 } }, // text before the key before it
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x01, 0x05 } }, // an integer after a text
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x41, 0x00, 0x05 } }, // bytes after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x80, 0x05 } }, // an array after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0xf9, 0x3c, 0x00, 0x05 } }, // a float after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x78, 0x1f, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', 'a', 'b', 'c', 'd', 'e', 0x05 } }, // a text longer than every field's name
    };
    for (cases, 0..) |case, number| {
        expectRefusedInChunks(ChunkStrict, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("key case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read checks a list's length against its bounds before it allocates, and a fixed array's against its size" {
    const Caps = struct {
        v: []const u16,
        w: [2]u16,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .v = .{ .min_len = 1, .max_len = 2 } } };
    };
    const valid = [_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x82, 0x01, 0x02 };
    try expectValueInChunks(Caps, .{}, chunk_read, .{ .v = &.{ 1, 2 }, .w = .{ 1, 2 } }, &valid);
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa2, 0x61, 'v', 0x83, 0x01, 0x02, 0x03, 0x61, 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa2, 0x61, 'v', 0x80, 0x61, 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthMismatch, &[_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x83, 0x01, 0x02, 0x03 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthMismatch, &[_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x81, 0x01 });
    // Over the bound: refused at the head, with nothing allocated.
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    for (0..12) |cut| {
        const got = chunkedOutcome(Caps, .{}, chunk_read, counting.allocator(), &[_]u8{ 0xa2, 0x61, 'v', 0x83, 0x01, 0x02, 0x03, 0x61, 'w', 0x82, 0x01, 0x02 }, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);

    // The same of a sorted map's entries, and its keys must ascend and be text.
    const ChunkLabeled = struct {
        m: zerde.SortedMap(u8),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2 } } };
    };
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 } };
    try expectValueInChunks(ChunkLabeled, .{}, chunk_read, .{ .m = .{ .entries = &entries } }, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.DuplicateField, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'm', 0xa1, 0x01, 0x01 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x61, 'm', 0xa3, 0x61, 'a', 0x01, 0x61, 'b', 0x02, 0x61, 'c', 0x03 });
    counting = std.testing.FailingAllocator.init(allocator, .{});
    for (0..13) |cut| {
        const got = chunkedOutcome(ChunkLabeled, .{}, chunk_read, counting.allocator(), &[_]u8{ 0xa1, 0x61, 'm', 0xa3, 0x61, 'a', 0x01, 0x61, 'b', 0x02, 0x61, 'c', 0x03 }, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
}

test "a resumable read of a Raw keeps to its bounds, and the containers of one are closed when it ends" {
    const Held = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .min_len = 3, .max_len = 8 } } };
    };
    try expectValueInChunks(Held, .{}, chunk_read, .{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0x02 } } }, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x01 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x89, 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    // A Raw that is itself deeper than the rest: closing it gives its levels back, or the list after it would be too deep.
    const Both = struct {
        a: zerde.cbor.Raw,
        b: []const []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .max_len = 16 } } };
    };
    const both = [_]u8{ 0xa2, 0x61, 'a', 0x81, 0x81, 0x80, 0x61, 'b', 0x81, 0x81, 0x60 };
    const four = .{ .mode = zerde.cbor.Mode.strict, .max_depth = 4 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (0..both.len + 1) |cut| _ = try readInChunks(Both, .{}, four, arena_state.allocator(), &both, &.{cut});
    try expectRefusedInChunks(Both, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_depth = 3 }, error.CborNestingTooDeep, &both);
}

test "a resumable decoder says when the value is complete, refuses what follows it, and repeats an error" {
    const Scalar = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Decoder = zerde.resumable.Decoder(Scalar, .{}, chunk_read);
    // Input that ends before the value is complete is refused, and stays refused.
    var short = Decoder.init(.{}, arena);
    try std.testing.expect(!(try short.feed(&[_]u8{ 0xa1, 0x61 })));
    try std.testing.expectError(error.UnexpectedEndOfInput, short.finish());
    try std.testing.expectError(error.UnexpectedEndOfInput, short.feed(&[_]u8{ 'n', 0x05 }));
    var decoder = Decoder.init(.{}, arena);
    try std.testing.expect(!(try decoder.feed(&.{})));
    try std.testing.expect(!(try decoder.feed(&[_]u8{ 0xa1, 0x61 })));
    try std.testing.expect(try decoder.feed(&[_]u8{ 'n', 0x05 }));
    // Complete: nothing more is welcome, and nothing is the same.
    try std.testing.expect(try decoder.feed(&.{}));
    try std.testing.expectEqual(@as(u8, 5), (try decoder.finish()).n);
    try std.testing.expectError(error.TrailingCharacters, decoder.feed(&[_]u8{0x00}));
    try std.testing.expectError(error.TrailingCharacters, decoder.feed(&.{}));
    try std.testing.expectError(error.TrailingCharacters, decoder.finish());
    // Trailing bytes in the chunk that completes it.
    var second = Decoder.init(.{}, arena);
    try std.testing.expectError(error.TrailingCharacters, second.feed(&[_]u8{ 0xa1, 0x61, 'n', 0x05, 0x00 }));
    // A refused value is refused again, whatever is fed.
    var third = Decoder.init(.{}, arena);
    try std.testing.expectError(error.UnexpectedType, third.feed(&[_]u8{0x05}));
    try std.testing.expectError(error.UnexpectedType, third.feed(&[_]u8{ 0xa1, 0x61, 'n', 0x05 }));
    try std.testing.expectError(error.UnexpectedType, third.finish());
}

test "a resumable decode charges the strings and the Raw it copies, and its region holds the largest the schema allows" {
    const CopiedRaw = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 1000 } } };
    };
    const CopiedText = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 500 } } };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 1000 };
    // The whole-input strict read keeps nothing in the output for either; the resumable one copies them.
    try std.testing.expect(wire.regionSizes(zerde.cbor, CopiedRaw, .{}, read).output < 1000);
    try std.testing.expect(wire.resumableRegionSizes(CopiedRaw, .{}, read).output >= 1000);
    try std.testing.expect(wire.resumableRegionSizes(CopiedText, .{}, read).output >= 500);
    try std.testing.expectEqual(wire.resumableRegionSizes(CopiedText, .{}, read).output, wire.maxResumableArenaSize(CopiedText, .{}, read));

    // A Raw of exactly its bound (an array of 997 zeros, 1000 bytes), in a region of exactly the bound, cut in sevens.
    var raw_item: std.ArrayList(u8) = .empty;
    defer raw_item.deinit(allocator);
    try raw_item.appendSlice(allocator, &.{ 0x99, 0x03, 0xe5 });
    try raw_item.appendNTimes(allocator, 0x00, 997);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w' });
    try input.appendSlice(allocator, raw_item.items);
    const sizes = comptime wire.resumableRegionSizes(CopiedRaw, .{}, read);
    var region: Region = .{};
    var decoder: wire.Resumable(CopiedRaw, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    var at: usize = 0;
    while (at < input.items.len) : (at += 7) _ = try decoder.feed(input.items[at..@min(at + 7, input.items.len)]);
    const decoded = try decoder.finish();
    try std.testing.expectEqualSlices(u8, raw_item.items, try region.memory().bytesOf(decoded.value.raw));
    try std.testing.expect(decoded.used <= sizes.output);
    // One byte more is over the bound of the field.
    try raw_item.appendSlice(allocator, &.{0x00});
    raw_item.items[2] = 0xe6;
    input.items.len = 5;
    try input.appendSlice(allocator, raw_item.items);
    decoder.init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(input.items));
    // The same for a text, which has no room beyond its bound.
    const text_sizes = comptime wire.resumableRegionSizes(CopiedText, .{}, read);
    var text_decoder: wire.Resumable(CopiedText, .{}, read) = undefined;
    text_decoder.init(region.bytes[0..text_sizes.output], region.base());
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x79, 0x01, 0xf4 });
    try text.appendNTimes(allocator, 'x', 500);
    _ = try text_decoder.feed(text.items);
    try std.testing.expectEqual(@as(usize, 500), (try text_decoder.finish()).value.s.len);
}

test "a resumable read decides absent, null and nested optionals once, at the head of the value, and not again where it goes on" {
    // The first item of the list is a null: a read that looked again after the head would take it for the field's own null.
    const Nulls = struct {
        v: ?[]const ?u8 = null,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .v = .{ .optional = .absent } } };
    };
    try expectChunked(Nulls, .{}, chunk_read, .{ .v = &.{ null, 5, null } });
    try expectChunked(Nulls, .{}, chunk_read, .{});
    // A nested optional field holding a struct: the part of it read before the cut is kept, and not made again.
    const Nested = struct {
        n: ??ChunkInner = null,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try expectChunked(Nested, .{}, chunk_read, .{ .n = @as(?ChunkInner, .{ .a = 1, .b = "xy" }) });
    try expectChunked(Nested, .{}, chunk_read, .{ .n = @as(?ChunkInner, null) });
    try expectChunked(Nested, .{}, chunk_read, .{});
}

test "a resumable read refuses a Raw whose keys repeat or do not ascend, as the whole read does" {
    const Held = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    try expectRefusedInChunks(Held, .{}, chunk_read, error.DuplicateField, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.UnexpectedTag, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x01 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x18, 0x01 });
}

test "a resumable read counts the items of the whole stream where it reads them, and refuses a claim over the budget before it allocates" {
    // {"a": [1], "b": 2}: six items, which the map's head (four) and the array's (one) do not foresee, so the count is the head of `b`'s value.
    const Budget = struct {
        a: []const u16,
        b: u16,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const mixed = [_]u8{ 0xa2, 0x61, 'a', 0x81, 0x01, 0x61, 'b', 0x02 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try readInChunks(Budget, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 6 }, arena_state.allocator(), &mixed, &.{4});
    try expectRefusedInChunks(Budget, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 5 }, error.TooManyItems, &mixed);
    // A list that claims more items than the budget has left is refused at its head, with nothing allocated for it.
    const Big = struct {
        list: []const u64,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const claim = [_]u8{ 0xa1, 0x64, 'l', 'i', 's', 't', 0x9a, 0x00, 0x0f, 0x42, 0x40 };
    var counting = std.testing.FailingAllocator.init(arena_state.allocator(), .{});
    for (0..claim.len + 1) |cut| {
        const got = chunkedOutcome(Big, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_items = 100 }, counting.allocator(), &claim, &.{cut});
        try std.testing.expectEqual(error.TooManyItems, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
}

// ---- a sorted map in the resumable write -----------------------------------------------------------------------

const long_key_bytes: [300]u8 = @splat('k');
const long_key: []const u8 = &long_key_bytes;
const inner_entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "x", .value = 1 }, .{ .key = "yy", .value = 255 } };
const window_entries = [_]zerde.SortedMap(zerde.SortedMap(u8)).Entry{
    .{ .key = "a", .value = .{ .entries = &inner_entries } },
    .{ .key = "bb", .value = .{ .entries = &.{} } },
    .{ .key = "q\"\\\n", .value = .{ .entries = &inner_entries } },
    .{ .key = "\xc3\xa9\xe2\x82\xac", .value = .{ .entries = &inner_entries } },
    .{ .key = long_key, .value = .{ .entries = &inner_entries } },
};
const WindowedMap = struct {
    head: u8,
    m: zerde.SortedMap(zerde.SortedMap(u8)),
    tail: []const u8,
    pub const serde = .{ .fields = .{ .m = .{ .max_len = 8 } } };
};

test "a sorted map is written in windows as it is written whole, in JSON and CBOR, a key longer than the window included" {
    const value: WindowedMap = .{ .head = 7, .m = .{ .entries = &window_entries }, .tail = "after the map" };
    try expectWindows(zerde.json, WindowedMap, value, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, value, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, value, .{}, .{ .deterministic = true });
    const empty: WindowedMap = .{ .head = 0, .m = .{ .entries = &.{} }, .tail = "" };
    try expectWindows(zerde.json, WindowedMap, empty, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, empty, .{}, .{ .deterministic = true });
    // A window of one token's room: a key goes through it a few bytes at a time.
    const got = try writeInWindows(zerde.json, WindowedMap, value, .{}, .{}, zerde.resumable.Writer(zerde.json, WindowedMap, .{}, .{}).min_window);
    defer allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"" ++ long_key ++ "\":{\"x\":1,\"yy\":255}") != null);
}

test "a resumable write of a sorted map refuses entries that are not in order, as the whole write does, before the entry" {
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "c", .value = 2 }, .{ .key = "b", .value = 3 } };
    const repeated = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } };
    const Holder = struct { m: zerde.SortedMap(u8) };
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        inline for (.{ .{ &entries, error.NonDeterministicEncoding }, .{ &repeated, error.DuplicateField } }) |case| {
            const value: Holder = .{ .m = .{ .entries = case[0] } };
            var resumed = zerde.resumable.Writer(Format, Holder, .{}, .{}).init();
            var window: [128]u8 = undefined;
            var written: std.ArrayList(u8) = .empty;
            defer written.deinit(allocator);
            while (true) {
                const filled = resumed.fill(value, &window) catch |err| {
                    try std.testing.expectEqual(case[1], err);
                    break;
                };
                try written.appendSlice(allocator, window[0..filled.len]);
                try std.testing.expect(!filled.done);
            }
        }
    }
}

// ---- stored CBOR rendered as JSON in windows --------------------------------------------------------------------

/// The JSON of the stored CBOR `stored` by reading it (strict) into the value writer: the whole-buffer render.
fn renderWhole(stored: []const u8, comptime json_cfg: anytype) ![]u8 {
    var reader = try zerde.cbor.pullReader(allocator, stored, .{ .mode = zerde.cbor.Mode.strict });
    defer reader.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, json_cfg);
    defer writer.deinit();
    while (try reader.next()) |event| try writer.writeEvent(event);
    try writer.finish();
    try reader.finish();
    return out.toOwnedSlice();
}

/// Every window of the resumable render, joined.
fn renderInWindows(comptime json_cfg: anytype, stored: []const u8, window_len: usize) ![]u8 {
    var render = zerde.resumable.Render(json_cfg).init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try render.fill(stored, window);
        try std.testing.expect(filled.len <= window_len);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
        try std.testing.expect(filled.len > 0);
    }
    try std.testing.expectEqual(@as(usize, 0), (try render.fill(stored, window)).len);
    return out.toOwnedSlice(allocator);
}

/// The render in windows is the whole render, for every window from the smallest to a few hundred bytes more and one that holds it all.
fn expectRenderWindows(comptime json_cfg: anytype, stored: []const u8) !void {
    const whole = try renderWhole(stored, json_cfg);
    defer allocator.free(whole);
    const min = zerde.resumable.Render(json_cfg).min_window;
    var size: usize = min;
    while (size < min + 300) : (size += 1) {
        const got = try renderInWindows(json_cfg, stored, size);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(whole, got);
    }
    const all = try renderInWindows(json_cfg, stored, whole.len + min);
    defer allocator.free(all);
    try std.testing.expectEqualStrings(whole, all);
}

const render_text: []const u8 = "text with \"quotes\", a \\ and a tab\t, a newline\n, a control \x01, \xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80, and so on and on";
const render_bytes_data: [500]u8 = blk: {
    var data: [500]u8 = undefined;
    for (&data, 0..) |*byte, index| byte.* = @truncate(index * 7);
    break :blk data;
};
const render_labels = [_]zerde.SortedMap(u32).Entry{
    .{ .key = "b", .value = 2 },
    .{ .key = "cc", .value = 4_000_000_000 },
    .{ .key = "d\"d", .value = 0 },
    .{ .key = "\xc3\xa9\xe2\x82\xac", .value = 1 },
    .{ .key = long_key, .value = 9 },
};
const render_rows = [_][]const u16{ &.{ 1, 2, 3 }, &.{}, &.{65535} };

const RenderInner = struct {
    flag: bool,
    note: ?[]const u8,
    pub const serde = .{ .fields = .{ .note = .{ .optional = .nullable } } };
};

const RenderDoc = struct {
    nothing: ?u8,
    yes: bool,
    no: bool,
    big: u64,
    neg: i64,
    half: f64,
    single: f64,
    double: f64,
    huge: f64,
    tiny: f64,
    zero: f64,
    negative_zero: f64,
    text: []const u8,
    long_text: []const u8,
    blob: zerde.ByteString,
    rows: []const []const u16,
    labels: zerde.SortedMap(u32),
    empty_labels: zerde.SortedMap(u8),
    inner: RenderInner,
    pub const serde = .{ .fields = .{ .nothing = .{ .optional = .nullable } } };
};

fn sampleRenderDoc(blob: []const u8) RenderDoc {
    return .{
        .nothing = null,
        .yes = true,
        .no = false,
        .big = std.math.maxInt(u64),
        .neg = std.math.minInt(i64),
        .half = 1.5,
        .single = 100000.0,
        .double = 0.1,
        .huge = 1e300,
        .tiny = 5e-324,
        .zero = 0.0,
        .negative_zero = -0.0,
        .text = render_text,
        .long_text = long_key,
        .blob = .{ .bytes = blob },
        .rows = &render_rows,
        .labels = .{ .entries = &render_labels },
        .empty_labels = .{ .entries = &.{} },
        .inner = .{ .flag = true, .note = null },
    };
}

test "stored CBOR is rendered as JSON in windows as it is rendered whole, for every window" {
    // By default bytes are written as JSON strings, so they must be text; base64 takes any.
    var stored = try writeCbor(sampleRenderDoc(long_key), .{}, .{ .deterministic = true });
    defer stored.deinit();
    try expectRenderWindows(.{}, stored.written());
    var binary = try writeCbor(sampleRenderDoc(&render_bytes_data), .{}, .{ .deterministic = true });
    defer binary.deinit();
    try expectRenderWindows(.{ .bytes = zerde.json.BytesEncoding.base64 }, binary.written());
    try expectRenderWindows(.{ .bytes = zerde.json.BytesEncoding.base64url, .trusted_text = true }, binary.written());
    try std.testing.expectError(error.InvalidUtf8, renderWhole(binary.written(), .{}));
    var render = zerde.resumable.Render(.{}).init();
    var window: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidUtf8, render.fill(binary.written(), &window));
    try expectRenderWindows(.{ .bytes = zerde.json.BytesEncoding.base64url, .trusted_text = true }, stored.written());
    // The pieces of a document: a scalar, an empty container, nested empty ones, a string longer than the window.
    inline for (.{
        &[_]u8{0x05},
        &[_]u8{0x20},
        &[_]u8{0xf5},
        &[_]u8{0xf6},
        &[_]u8{ 0xf9, 0x3c, 0x00 },
        &[_]u8{0x80},
        &[_]u8{0xa0},
        &[_]u8{ 0x82, 0x80, 0xa0 },
        &[_]u8{ 0xa1, 0x60, 0xa1, 0x61, 'k', 0x80 },
        &[_]u8{0x60},
        &[_]u8{0x40},
        &[_]u8{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        &[_]u8{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
    }) |item| try expectRenderWindows(.{}, item);
    // Containers 128 deep, which is as deep as there is room for.
    const deep = try nestedCbor(127, 0x81);
    defer allocator.free(deep);
    try expectRenderWindows(.{}, deep);
}

test "the first window of a render refuses what cannot be rendered, with the error of the whole render, and writes nothing" {
    const Case = struct { err: anyerror, stored: []const u8 };
    const deep = try nestedCbor(128, 0x81);
    defer allocator.free(deep);
    // Faults after more than a window: the first window must already refuse them.
    var late_nan: std.ArrayList(u8) = .empty;
    defer late_nan.deinit(allocator);
    try late_nan.appendSlice(allocator, &.{ 0x82, 0x79, 0x01, 0x2c });
    try late_nan.appendNTimes(allocator, 'k', 300);
    try late_nan.appendSlice(allocator, &.{ 0xf9, 0x7e, 0x00 });
    var late_key: std.ArrayList(u8) = .empty;
    defer late_key.deinit(allocator);
    try late_key.appendSlice(allocator, &.{ 0x82, 0x79, 0x01, 0x2c });
    try late_key.appendNTimes(allocator, 'k', 300);
    try late_key.appendSlice(allocator, &.{ 0xa1, 0x01, 0x01 });
    const cases = [_]Case{
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa1, 0x01, 0x01 } }, // an integer key
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa1, 0x41, 'k', 0x01 } }, // a byte string key
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa2, 0x61, 'a', 0x01, 0xf5, 0x01 } }, // a bool key, after a good entry
        .{ .err = error.NonFiniteFloat, .stored = &.{ 0xf9, 0x7e, 0x00 } },
        .{ .err = error.NonFiniteFloat, .stored = &.{ 0x82, 0x01, 0xf9, 0x7c, 0x00 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 } },
        .{ .err = error.DuplicateField, .stored = &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0x18, 0x05 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0x9f, 0xff } },
        .{ .err = error.UnexpectedTag, .stored = &.{ 0xc1, 0x01 } },
        .{ .err = error.InvalidUtf8, .stored = &.{ 0x62, 0xff, 0xff } },
        .{ .err = error.UnexpectedEndOfInput, .stored = &.{ 0x82, 0x01 } },
        .{ .err = error.TrailingCharacters, .stored = &.{ 0x01, 0x02 } },
        .{ .err = error.CborNestingTooDeep, .stored = deep },
        .{ .err = error.NonFiniteFloat, .stored = late_nan.items },
        .{ .err = error.UnexpectedType, .stored = late_key.items },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("render case {d}\n", .{number});
        try std.testing.expectError(case.err, renderWhole(case.stored, .{}));
        var render = zerde.resumable.Render(.{}).init();
        var window: [128]u8 = undefined;
        try std.testing.expectError(case.err, render.fill(case.stored, &window));
    }
    // A window smaller than one token is refused, and the item is not touched.
    var render = zerde.resumable.Render(.{}).init();
    var small: [zerde.resumable.Render(.{}).min_window - 1]u8 = undefined;
    try std.testing.expectError(error.WindowTooSmall, render.fill(&.{0x05}, &small));
}

const StreamItem = struct {
    label: []const u8,
    data: zerde.ByteString,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .label = .{ .max_len = 16 }, .data = .{ .max_len = 6000 } } };
};

const StreamMsg = struct {
    id: u32,
    name: []const u8,
    blob: zerde.ByteString,
    items: []const StreamItem,
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .name = .{ .max_len = 3000 },
        .blob = .{ .max_len = 6000 },
        .items = .{ .max_len = 4 },
        .raw = .{ .max_len = 40 },
    } };
};

const stream_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 6000, .max_items = 100, .max_input_bytes = 20000 };

/// The decode of `input` that is cut at `cuts` in a region of exactly `streamRegionSizes`: every text and byte string is a span of
/// `input` itself (its position in the stream), and the arrays, the `Raw` and the sorted map's keys are spans of the region.
fn expectStreamSpans(input: []const u8, expected: StreamMsg, cuts: []const usize) !void {
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    var region: Region = .{};
    var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    var from: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[from..cut]);
        from = cut;
    }
    _ = try decoder.feed(input[from..]);
    const decoded = try decoder.finish();
    try std.testing.expect(decoded.used <= sizes.output);
    const stream: wire.Memory = .{ .base = @intFromPtr(input.ptr), .regions = &.{input} };
    const memory = region.memory();
    const value = decoded.value;
    try std.testing.expectEqual(expected.id, value.id);
    try std.testing.expectEqualSlices(u8, expected.name, try stream.bytesOf(value.name));
    try std.testing.expectEqualSlices(u8, expected.blob.bytes, try stream.bytesOf(value.blob));
    const items = try memory.listOf(wire.Wire(StreamItem), value.items);
    try std.testing.expectEqual(expected.items.len, items.len);
    for (expected.items, items) |want, got| {
        try std.testing.expectEqualSlices(u8, want.label, try stream.bytesOf(got.label));
        try std.testing.expectEqualSlices(u8, want.data.bytes, try stream.bytesOf(got.data));
    }
    try std.testing.expectEqualSlices(u8, expected.raw.bytes, try memory.bytesOf(value.raw));
}

test "a resumable decode that leaves strings in the stream gives their positions, at every cut, in a region that holds none of them" {
    // Text that is not ASCII, so a cut falls inside a character; a byte string longer than the whole region.
    var name: [200]u8 = undefined;
    for (0..100) |at| {
        name[at * 2] = 0xc3;
        name[at * 2 + 1] = 0xa9;
    }
    var blob: [5000]u8 = undefined;
    for (&blob, 0..) |*byte, at| byte.* = @truncate(at *% 7);
    const items = [_]StreamItem{
        .{ .label = "", .data = .{ .bytes = "" } },
        .{ .label = "sécond", .data = .{ .bytes = &blob } },
        .{ .label = "third", .data = .{ .bytes = "xyz" } },
    };
    const raw = [_]u8{ 0x83, 0x01, 0x02, 0x03 };
    const expected: StreamMsg = .{ .id = 70000, .name = &name, .blob = .{ .bytes = &blob }, .items = &items, .raw = .{ .bytes = &raw } };
    const input = try deterministicBytes(StreamMsg, .{}, expected);
    defer allocator.free(input);

    // The region is a fraction of the input, and holds no string: the arrays, the keys and the Raw only.
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    try std.testing.expect(sizes.output < 1200);
    try std.testing.expect(sizes.output * 4 < input.len);
    try std.testing.expect(wire.resumableRegionSizes(StreamMsg, .{}, stream_read).output > blob.len + name.len);
    try std.testing.expectEqual(sizes.output, wire.maxStreamArenaSize(StreamMsg, .{}, stream_read));

    try expectStreamSpans(input, expected, &.{});
    for (0..input.len + 1) |cut| try expectStreamSpans(input, expected, &.{cut});
    var step: usize = 1;
    while (step < 70) : (step = step * 3 + 1) {
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(allocator);
        var at: usize = step;
        while (at < input.len) : (at += step) try cuts.append(allocator, at);
        try expectStreamSpans(input, expected, cuts.items);
    }
}

test "a resumable decode that leaves strings in the stream refuses what the whole read refuses, and a position past 4 GiB" {
    const input_ok = try deterministicBytes(StreamMsg, .{}, .{ .id = 1, .name = "ok", .blob = .{ .bytes = "b" }, .items = &.{}, .raw = .{ .bytes = &.{0x01} } });
    defer allocator.free(input_ok);
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    var region: Region = .{};
    // Invalid UTF-8 in the name, cut at every offset: refused once the character is whole.
    const bad = try allocator.dupe(u8, input_ok);
    defer allocator.free(bad);
    const name_at = std.mem.indexOf(u8, bad, "ok").?;
    // A character the text ends in the middle of is refused too, at the end of the text.
    for ([_][2]u8{ .{ 0xc3, 0x28 }, .{ 'o', 0xc3 } }) |pair| {
        bad[name_at] = pair[0];
        bad[name_at + 1] = pair[1];
        for (0..bad.len + 1) |cut| {
            var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
            decoder.init(region.bytes[0..sizes.output], region.base());
            const first = decoder.feed(bad[0..cut]);
            if (first) |_| {
                try std.testing.expectError(error.InvalidUtf8, decoder.feed(bad[cut..]));
            } else |err| try std.testing.expectEqual(error.InvalidUtf8, err);
        }
    }
    // A text over its bound is refused from its head, before any of it is read.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    try long.appendSlice(allocator, &.{ 0xa6, 0x62, 'i', 'd', 0x01, 0x63, 'r', 'a', 'w', 0x01, 0x64, 'b', 'l', 'o', 'b', 0x40, 0x64, 'n', 'a', 'm', 'e', 0x79, 0x0b, 0xb9 });
    var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(long.items));
    // The span of a string whose position does not fit 32 bits.
    var sink: wire.WireSink = undefined;
    try std.testing.expectError(error.OffsetOutOfRange, sink.span([]const u8, 0xffff_fff0, 0x20));
    try std.testing.expectEqual(wire.Span{ .offset = 0xffff_fff0, .len = 0x0f }, try sink.span([]const u8, 0xffff_fff0, 0x0f));
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 0 }, try sink.span([]const u8, 123, 0));
}

const StreamKeyed = struct {
    name: []const u8,
    labels: zerde.SortedMap(zerde.ByteString),
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 40 }, .labels = .{ .max_len = 3, .elem = .{ .max_len = 40 } } } };
};

test "a resumable decode that leaves strings in the stream keeps a sorted map's keys, and they are compared, at every cut" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 50, .max_input_bytes = 1000 };
    const Entry = zerde.SortedMap(zerde.ByteString).Entry;
    const entries = [_]Entry{ .{ .key = "a", .value = .{ .bytes = "one" } }, .{ .key = "bb", .value = .{ .bytes = "two" } }, .{ .key = "ccc", .value = .{ .bytes = "" } } };
    const expected: StreamKeyed = .{ .name = "named", .labels = .{ .entries = &entries } };
    const input = try deterministicBytes(StreamKeyed, .{}, expected);
    defer allocator.free(input);
    const sizes = comptime wire.streamRegionSizes(StreamKeyed, .{}, read);
    // Three keys of up to 64 bytes are charged, and the value strings and the name are not.
    try std.testing.expect(sizes.output >= 3 * 64 + 256);
    try std.testing.expect(wire.resumableRegionSizes(StreamKeyed, .{}, read).output >= sizes.output + 40 + 3 * 40);
    const stream: wire.Memory = .{ .base = @intFromPtr(input.ptr), .regions = &.{input} };
    var region: Region = .{};
    for (0..input.len + 1) |cut| {
        var decoder: wire.StreamResumable(StreamKeyed, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expectEqualSlices(u8, "named", try stream.bytesOf(decoded.value.name));
        const got = try region.memory().listOf(wire.Wire(Entry), decoded.value.labels.entries);
        try std.testing.expectEqual(@as(usize, 3), got.len);
        for (entries, got) |want, have| {
            try std.testing.expectEqualSlices(u8, want.key, try region.memory().bytesOf(have.key));
            try std.testing.expectEqualSlices(u8, want.value.bytes, try stream.bytesOf(have.value));
        }
    }
}

test "a resumable decode holds a Raw that fills the input in a region of exactly its bound, fed a byte at a time" {
    const BigRaw = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 20000 } } };
    };
    // The Raw's own bound and the string bound are far above what the input allows, which is what clamps the charge.
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 20000, .max_input_bytes = 6000 };
    const sizes = comptime wire.resumableRegionSizes(BigRaw, .{}, read);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x59, 0x17, 0x60 });
    try input.appendNTimes(allocator, 0xff, 5984);
    try std.testing.expect(input.items.len <= 6000);
    var region: Region = .{};
    var decoder: wire.Resumable(BigRaw, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    for (input.items) |byte| _ = try decoder.feed(&.{byte});
    const decoded = try decoder.finish();
    try std.testing.expectEqualSlices(u8, input.items[5..], try region.memory().bytesOf(decoded.value.raw));
    try std.testing.expect(decoded.used <= sizes.output);
    // The bytes it grows through are never more than the stream may still hold, wherever the item starts.
    try std.testing.expect(sizes.output <= 6000 + 256);
}

test "a fixed array read from an array of unstated length takes exactly its length, and frees what it read when it does not" {
    // JSON states no length: too few items is refused at the end, too many at the first one past it.
    try expectJsonError([3]u16, error.LengthMismatch, "[]");
    try expectJsonError([3]u16, error.LengthMismatch, "[1,2]");
    try expectJsonError([3]u16, error.LengthMismatch, "[1,2,3,4]");
    try std.testing.expectEqual([3]u16{ 1, 2, 3 }, try zerde.json.parseSlice([3]u16, allocator, "[1,2,3]"));
    // Owning elements read before the short end are freed (the testing allocator reports a leak).
    try expectJsonError([3][]const u8, error.LengthMismatch, "[\"a\",\"b\"]");
}

test "a resumable decode that leaves strings in the stream holds a text to its least length too, at every cut" {
    const Short = struct {
        name: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .min_len = 2, .max_len = 10 } } };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_input_bytes = 100 };
    const sizes = comptime wire.streamRegionSizes(Short, .{}, read);
    var region: Region = .{};
    const too_short = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x61, 'x' };
    const enough = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x62, 'x', 'y' };
    for (0..too_short.len + 1) |cut| {
        var decoder: wire.StreamResumable(Short, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        const first = decoder.feed(too_short[0..cut]);
        if (first) |_| {
            try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(too_short[cut..]));
        } else |err| try std.testing.expectEqual(error.LengthOutOfBounds, err);
    }
    var decoder: wire.StreamResumable(Short, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    _ = try decoder.feed(&enough);
    try std.testing.expectEqual(wire.Span{ .offset = 7, .len = 2 }, (try decoder.finish()).value.name);
}

// ---- Keys and names of TOML, YAML, ZON, BSON and msgpack: compared where they are read --------------------------

const NameColor = enum { red, green };
const NamedFields = struct { a: u8, c: NameColor };
const NoFields = struct {};

fn allocationsOf(comptime Format: type, comptime T: type, input: []const u8) !usize {
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const value = try zerde.parseSliceAliased(Format, T, counting.allocator(), input);
    _ = value;
    return counting.allocations;
}

/// A read of declared keys and of an enum's name allocates what a read that ignores every member does: the
/// document the format builds first, and nothing for the keys and names themselves.
fn expectNamesFree(comptime Format: type, input: []const u8) !void {
    try std.testing.expectEqual(try allocationsOf(Format, NoFields, input), try allocationsOf(Format, NamedFields, input));
}

test "TOML and YAML read a declared key and an enum name without allocating" {
    try expectNamesFree(zerde.toml, "a = 1\nc = \"red\"\n");
    try expectNamesFree(zerde.toml, "a = 1\nc = \"r\\u0065d\"\n");
    try expectNamesFree(zerde.yaml, "a: 1\nc: red\n");
    try expectNamesFree(zerde.yaml, "a: 1\nc: \"red\"\n");
    const toml = try zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"gre\\u0065n\"\n");
    try std.testing.expectEqual(NameColor.green, toml.c);
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"blue\"\n"));
    // Longer than every name, and one of them up to there.
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"greener\"\n"));
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.yaml, NamedFields, allocator, "a: 1\nc: greener\n"));
}

test "ZON reads an enum's name from a string literal without allocating" {
    // A literal in escapes, an enum literal and a plain literal: the same allocations as a read of no member.
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = \"r\\x65d\" }");
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = \"red\" }");
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = .red }");
    const green = try zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"gre\\x65n\" }");
    try std.testing.expectEqual(NameColor.green, green.c);
    // A name is the exact length of the longest one, or it is none; a longer literal is read to its end.
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"gre\\x65en\" }"));
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"reddddddddddddddddddddd\" }"));
    try std.testing.expectError(error.InvalidStringLiteral, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"reddddddddddddddddddddd\\q\" }"));
    try std.testing.expectError(error.InvalidStringLiteral, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"r\\q\" }"));
}

test "BSON and msgpack read a declared key and an enum name without allocating" {
    const bson = [_]u8{ 23, 0, 0, 0, 0x10, 'a', 0, 1, 0, 0, 0, 0x02, 'c', 0, 4, 0, 0, 0, 'r', 'e', 'd', 0, 0 };
    try std.testing.expectEqual(@as(usize, 0), try allocationsOf(zerde.bson, NamedFields, &bson));
    const msgpack = [_]u8{ 0x82, 0xa1, 'a', 0x01, 0xa1, 'c', 0xa3, 'r', 'e', 'd' };
    try std.testing.expectEqual(@as(usize, 0), try allocationsOf(zerde.msgpack, NamedFields, &msgpack));
    const got = try zerde.parseSliceAliased(zerde.msgpack, NamedFields, allocator, &msgpack);
    try std.testing.expectEqual(NameColor.red, got.c);
}

/// Reads `{a: 1, c: "red"}` member by member and hands every key and string read the failing allocator, so a read
/// that allocates for a key or a name, even to free it again, is `error.OutOfMemory` here whatever the document built.
fn expectKeyReadsFree(deserializer: anytype) !void {
    const none = std.testing.failing_allocator;
    try deserializer.beginObject();
    const first = (try deserializer.nextObjectField(none)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a", first.bytes);
    try std.testing.expect(!first.allocated);
    _ = try deserializer.readNumber();
    const second = (try deserializer.nextObjectField(none)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("c", second.bytes);
    try std.testing.expect(!second.allocated);
    const name = try deserializer.readString(none);
    try std.testing.expectEqualStrings("red", name.bytes);
    try std.testing.expect(!name.allocated);
    try std.testing.expectEqual(@as(?zerde.typed.StringToken, null), try deserializer.nextObjectField(none));
}

test "a key and a string are read by every format with no allocation, whatever the allocator" {
    var toml = try zerde.toml.sliceDeserializer(allocator, "a = 1\nc = \"red\"\n", .{});
    defer toml.deinit(allocator);
    try expectKeyReadsFree(&toml);
    var yaml = try zerde.yaml.sliceDeserializer(allocator, "a: 1\nc: red\n", .{});
    defer yaml.deinit(allocator);
    try expectKeyReadsFree(&yaml);
    var zon = try zerde.zon.sliceDeserializer(allocator, ".{ .a = 1, .c = .red }", .{});
    defer zon.deinit(allocator);
    try expectKeyReadsFree(&zon);
    var msgpack = try zerde.msgpack.sliceDeserializer(allocator, &.{ 0x82, 0xa1, 'a', 0x01, 0xa1, 'c', 0xa3, 'r', 'e', 'd' }, .{});
    defer msgpack.deinit(allocator);
    try expectKeyReadsFree(&msgpack);
    var bson = try zerde.bson.sliceDeserializer(allocator, &.{ 23, 0, 0, 0, 0x10, 'a', 0, 1, 0, 0, 0, 0x02, 'c', 0, 4, 0, 0, 0, 'r', 'e', 'd', 0, 0 }, .{});
    defer bson.deinit(allocator);
    try expectKeyReadsFree(&bson);
}

// ---- negative zero: `refuse_negative_zero` on a read, `normalize_negative_zero` on a write ----------------------------------

const negative_zero_heads = [_][]const u8{
    &.{ 0xf9, 0x80, 0x00 },
    &.{ 0xfa, 0x80, 0x00, 0x00, 0x00 },
    &.{ 0xfb, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
};

/// `{"v": <head>}`, the item a body of one float is.
fn floatBody(head: []const u8) !std.ArrayList(u8) {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    try body.appendSlice(allocator, &.{ 0xa1, 0x61, 'v' });
    try body.appendSlice(allocator, head);
    return body;
}

test "refuse_negative_zero refuses -0.0 in every width, wherever it is, and the default reads it" {
    const refuse = .{ .refuse_negative_zero = true };
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, refuse));
        const read = try zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, .{});
        try std.testing.expect(read.v == 0 and std.math.signbit(read.v));
    }
    // In the strict mode of a deterministic read, where the half float is the one form of it.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, .{ .mode = .strict, .refuse_negative_zero = true }));
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, .{ .mode = .strict });
    // In a skipped value, in a skipped key, inside a skipped array, and in a `Raw` item.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x81, 0xf9, 0x80, 0x00 }, .{}, refuse));
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xf9, 0x80, 0x00, 0x01 }, .{}, refuse));
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0xf9, 0x80, 0x00, 0x01 }, .{}, refuse));
    const Boxed = struct { raw: zerde.cbor.Raw };
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Boxed, allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0x01, 0xf9, 0x80, 0x00 }, .{}, refuse));
    // The pull reader reads the same way.
    var pull = try zerde.cbor.pullReader(allocator, &.{ 0xf9, 0x80, 0x00 }, refuse);
    defer pull.deinit();
    try std.testing.expectError(error.NegativeZero, pull.next());
    // What is not -0.0 is read: +0 in every width, the smallest negative half, a negative single that is not zero, and -1.
    const fine = [_][]const u8{
        &.{ 0xf9, 0x00, 0x00 },
        &.{ 0xfa, 0x00, 0x00, 0x00, 0x00 },
        &.{ 0xfb, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        &.{ 0xf9, 0x80, 0x01 },
        &.{ 0xfa, 0x80, 0x00, 0x00, 0x01 },
        &.{ 0xfb, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 },
        &.{ 0xf9, 0xbc, 0x00 },
    };
    for (fine) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        _ = try zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, refuse);
    }
}

test "a resumable read honours refuse_negative_zero in a field and inside a Raw, as the whole read does" {
    const Holder = struct {
        t: []const u8,
        raw: zerde.cbor.Raw,
        f: f64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    // Keys in encoded order: "f", "t", "raw".
    const field = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x80, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x01 };
    const inside_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x81, 0xf9, 0x80, 0x00 };
    const refuse = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    for ([_][]const u8{ &field, &inside_raw }) |input| {
        try expectRefusedInChunks(Holder, .{}, refuse, error.NegativeZero, input);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const whole = try zerde.cbor.parseSliceWith(Holder, arena_state.allocator(), input, .{}, strict);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, strict, arena_state.allocator(), input, &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
}

const ZeroFloats = struct { h: f16, s: f32, d: f64 };

test "normalize_negative_zero writes -0.0 as +0 in every width, and leaves every other float and the default alone" {
    const normalize = .{ .normalize_negative_zero = true, .deterministic = true };
    var out = try writeCbor(Real{ .v = -0.0 }, .{}, normalize);
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 }, out.written());
    var plain = try writeCbor(Real{ .v = -0.0 }, .{}, .{ .deterministic = true });
    defer plain.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, plain.written());
    // Without `deterministic` a float keeps its width (here a double), and still has no sign.
    var wide = try writeCbor(Real{ .v = -0.0 }, .{}, .{ .normalize_negative_zero = true });
    defer wide.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 'v', 0xfb, 0, 0, 0, 0, 0, 0, 0, 0, 0xff }, wide.written());
    // Half, single and double fields, deterministic or not: what is written reads back with the refusal on.
    inline for (.{ .{ .normalize_negative_zero = true }, normalize }) |cfg| {
        var zeros = try writeCbor(ZeroFloats{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg);
        defer zeros.deinit();
        const back = try zerde.cbor.parseSliceWith(ZeroFloats, allocator, zeros.written(), .{}, .{ .refuse_negative_zero = true });
        try std.testing.expect(!std.math.signbit(back.h) and !std.math.signbit(back.s) and !std.math.signbit(back.d));
    }
    // Other floats are written as they were: a negative number, the smallest negative half, a NaN and an infinity.
    for ([_]f64{ -1.5, -5.960464477539063e-8, std.math.nan(f64), -std.math.inf(f64), 0.0 }) |value| {
        var same = try writeCbor(Real{ .v = value }, .{}, normalize);
        defer same.deinit();
        var base = try writeCbor(Real{ .v = value }, .{}, .{ .deterministic = true });
        defer base.deinit();
        try std.testing.expectEqualSlices(u8, base.written(), same.written());
    }
}

test "normalize_negative_zero refuses a Raw or extras item that holds -0.0, which a write copies as it is" {
    const Boxed = struct { raw: zerde.cbor.Raw };
    const holds = Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x80, 0x00 } } };
    inline for ([_]bool{ false, true }) |deterministic| {
        var plain = try writeCbor(holds, .{}, .{ .deterministic = deterministic });
        plain.deinit();
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, holds, .{}, .{ .deterministic = deterministic, .normalize_negative_zero = true }));
    }
    // A Raw without one is written.
    var fine = try writeCbor(Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x00, 0x00 } } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true });
    fine.deinit();
    // The same for the extras of a struct.
    const input = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'x', 0xf9, 0x80, 0x00 };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    var kept = try writeCbor(decoded, .{}, .{ .deterministic = true });
    kept.deinit();
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, decoded, .{}, .{ .deterministic = true, .normalize_negative_zero = true }));
}

test "the value writer and the encoder of a hook normalize -0.0 on request, and a Raw is rewritten or refused" {
    inline for ([_]bool{ false, true }) |deterministic| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic, .normalize_negative_zero = true });
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeFloat(-0.0);
        try writer.writeFloat(-2.0);
        try writer.endArray();
        try writer.finish();
        const zero_bytes: []const u8 = if (deterministic) &.{ 0xf9, 0x00, 0x00 } else &.{ 0xfb, 0, 0, 0, 0, 0, 0, 0, 0 };
        const two_bytes: []const u8 = if (deterministic) &.{ 0xf9, 0xc0, 0x00 } else &.{ 0xfb, 0xc0, 0, 0, 0, 0, 0, 0, 0 };
        try std.testing.expectEqualSlices(u8, zero_bytes, out.written()[1..][0..zero_bytes.len]);
        try std.testing.expectEqualSlices(u8, two_bytes, out.written()[1 + zero_bytes.len ..]);
        // The default keeps the sign.
        out.clearRetainingCapacity();
        var keeping = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic });
        defer keeping.deinit();
        try keeping.writeFloat(-0.0);
        try std.testing.expect(out.written()[0] == (if (deterministic) @as(u8, 0xf9) else 0xfb));
        try std.testing.expect(out.written()[1] == 0x80);
        // A Raw: a deterministic write puts it in canonical form, without the sign; another refuses it.
        out.clearRetainingCapacity();
        var raw = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic, .normalize_negative_zero = true });
        defer raw.deinit();
        const item = [_]u8{ 0x82, 0x01, 0xfa, 0x80, 0x00, 0x00, 0x00 };
        if (deterministic) {
            try raw.writeRaw(&item);
            try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x01, 0xf9, 0x00, 0x00 }, out.written());
        } else {
            try std.testing.expectError(error.NegativeZero, raw.writeRaw(&item));
        }
    }
    // The encoder of a hook.
    var buffer: [16]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&buffer);
    var encoder: zerde.cbor.Encoder = .{ .writer = &fixed, .deterministic = true, .normalize_zero = true };
    try encoder.writeFloat(-0.0);
    try std.testing.expectEqualSlices(u8, &.{ 0xf9, 0x00, 0x00 }, fixed.buffered());
    try std.testing.expectError(error.NegativeZero, encoder.writeRaw(&.{ 0xf9, 0x80, 0x00 }));
    var kept = std.Io.Writer.fixed(&buffer);
    var keeping: zerde.cbor.Encoder = .{ .writer = &kept, .deterministic = true };
    try keeping.writeFloat(-0.0);
    try std.testing.expectEqualSlices(u8, &.{ 0xf9, 0x80, 0x00 }, kept.buffered());
}

test "canonicalizeWith and canonicalizeIntoWith write -0.0 as +0, keys in the order they are written, and the default keeps it" {
    // A map of 0.5 and -0.0 as keys: -0.0 sorts after 0.5 as 0xf98000 and before it as 0xf90000.
    const input = [_]u8{ 0xa2, 0xf9, 0x38, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02, 0x00 };
    const kept = [_]u8{ 0xa2, 0xf9, 0x38, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02 };
    const normalized = [_]u8{ 0xa2, 0xf9, 0x00, 0x00, 0x02, 0xf9, 0x38, 0x00, 0x01 };
    const item = input[0 .. input.len - 1];
    const heap_kept = try zerde.cbor.canonicalize(allocator, item);
    defer allocator.free(heap_kept);
    try std.testing.expectEqualSlices(u8, &kept, heap_kept);
    const heap_normalized = try zerde.cbor.canonicalizeWith(allocator, item, .{ .normalize_negative_zero = true });
    defer allocator.free(heap_normalized);
    try std.testing.expectEqualSlices(u8, &normalized, heap_normalized);
    var dst: [32]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(8)]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &kept, try zerde.cbor.canonicalizeInto(&dst, &scratch, item));
    try std.testing.expectEqualSlices(u8, &normalized, try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, item, .{ .normalize_negative_zero = true }));
    // 0.0 and -0.0 as keys of one map are still one key twice.
    const both = [_]u8{ 0xa2, 0xf9, 0x00, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02 };
    try std.testing.expectError(error.DuplicateField, zerde.cbor.canonicalizeWith(allocator, &both, .{ .normalize_negative_zero = true }));
    try std.testing.expectError(error.DuplicateField, zerde.cbor.canonicalizeIntoWith(&dst, &scratch, &both, .{ .normalize_negative_zero = true }));
    // Every width of -0.0, as a value, is the half +0.
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        const want = [_]u8{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 };
        try std.testing.expectEqualSlices(u8, &want, try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, body.items, .{ .normalize_negative_zero = true }));
        const heap = try zerde.cbor.canonicalizeWith(allocator, body.items, .{ .normalize_negative_zero = true });
        defer allocator.free(heap);
        try std.testing.expectEqualSlices(u8, &want, heap);
    }
}

test "a public body with -0 is stored as +0: a lenient read that does not refuse, then a write that normalizes, from JSON or CBOR alike" {
    const store = .{ .deterministic = true, .normalize_negative_zero = true };
    const refuse_strict = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    // The JSON body and the CBOR bodies (each width of -0.0) are the same value, with its sign, to the lenient read.
    const from_json = try zerde.json.parseSlice(Real, allocator, "{\"v\":-0}");
    try std.testing.expect(from_json.v == 0 and std.math.signbit(from_json.v));
    var from_json_bytes = try writeCbor(from_json, .{}, store);
    defer from_json_bytes.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 }, from_json_bytes.written());
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        const lenient = try zerde.cbor.parseSlice(Real, allocator, body.items);
        try std.testing.expect(std.math.signbit(lenient.v));
        var stored = try writeCbor(lenient, .{}, store);
        defer stored.deinit();
        try std.testing.expectEqualSlices(u8, from_json_bytes.written(), stored.written());
        // The same bytes by rewriting the body itself.
        var dst: [16]u8 = undefined;
        var scratch: [zerde.cbor.canonicalScratchSize(4)]u8 = undefined;
        try std.testing.expectEqualSlices(u8, from_json_bytes.written(), try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, body.items, .{ .normalize_negative_zero = true }));
    }
    // A strict read of frames and stored values that refuses -0.0 takes what was stored.
    const stored = try zerde.cbor.parseSliceWith(Real, allocator, from_json_bytes.written(), .{}, refuse_strict);
    try std.testing.expect(stored.v == 0 and !std.math.signbit(stored.v));
    // And the same read refuses the body itself.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, refuse_strict));
}

/// A value written by a hook, whose encoder is the one the write config sets up: it writes -0.0 and a raw item that holds one.
const ZeroHook = struct {
    raw: bool,

    pub fn zerdeEncode(self: ZeroHook, encoder: anytype) anyerror!void {
        if (self.raw) return encoder.writeRaw(&.{ 0xf9, 0x80, 0x00 });
        try encoder.writeFloat(-0.0);
    }
};

test "the encoder a hook is given normalizes -0.0 and refuses a raw item that holds it, as the write config says" {
    const Hooked = struct { z: ZeroHook };
    var out = try writeCbor(Hooked{ .z = .{ .raw = false } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true });
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0xf9, 0x00, 0x00 }, out.written());
    var kept = try writeCbor(Hooked{ .z = .{ .raw = false } }, .{}, .{ .deterministic = true });
    defer kept.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0xf9, 0x80, 0x00 }, kept.written());
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, Hooked{ .z = .{ .raw = true } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true }));
}

test "a resumable write normalizes -0.0 and refuses a Raw that holds it, for any window" {
    const cfg = .{ .deterministic = true, .normalize_negative_zero = true };
    try expectWindows(zerde.cbor, ZeroFloats, .{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg);
    const min = zerde.resumable.Writer(zerde.cbor, ZeroFloats, .{}, cfg).min_window;
    const got = try writeInWindows(zerde.cbor, ZeroFloats, .{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg, min);
    defer allocator.free(got);
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0x61, 'd', 0xf9, 0x00, 0x00, 0x61, 'h', 0xf9, 0x00, 0x00, 0x61, 's', 0xf9, 0x00, 0x00 }, got);
    const Boxed = struct { raw: zerde.cbor.Raw };
    const holds = Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x80, 0x00 } } };
    const raw_min = zerde.resumable.Writer(zerde.cbor, Boxed, .{}, cfg).min_window;
    try std.testing.expectError(error.NegativeZero, writeInWindows(zerde.cbor, Boxed, holds, .{}, cfg, raw_min + 8));
}

// ---- a packed struct is one integer ---------------------------------------------------------------------------

const Access = enum(u2) { none, read, write };
const PackedFlags = packed struct(u8) { read: bool = false, write: bool = false, level: u3 = 0, _: u3 = 0 };
const PackedMode = packed struct(u8) { mode: Access = .none, _: u6 = 0 };
const PackedInner = packed struct(u4) { mode: Access = .none, _: u2 = 0 };
const PackedOuter = packed struct(u8) { inner: PackedInner = .{}, extra: u4 = 0 };
const PackedSigned = packed struct(i32) { low: u16 = 0, high: i16 = 0 };
const PackedSmall = packed struct(u3) { a: u1 = 0, b: u2 = 0 };
const PackedNegative = packed struct(i3) { a: i3 = 0 };

fn PackedHolder(comptime P: type) type {
    return struct { id: u8, held: P, many: []const P };
}

/// `value` is written and read back as itself in every format, through the typed read, a list of the type included.
fn expectPackedRoundTrips(comptime P: type, value: P, other: P) !void {
    const H = PackedHolder(P);
    const many = [_]P{ value, other, value };
    const holder: H = .{ .id = 7, .held = value, .many = &many };
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, holder, .{}, .{});
        const back = try Format.parseSlice(H, allocator, out.written());
        defer zerde.free(allocator, back);
        try std.testing.expectEqual(holder.id, back.id);
        try std.testing.expectEqual(value, back.held);
        try std.testing.expectEqualSlices(P, holder.many, back.many);
    }
}

test "a packed struct field round trips in every format, as its backing integer" {
    try expectPackedRoundTrips(PackedFlags, .{ .read = true, .level = 5 }, .{ .write = true, .level = 7 });
    try expectPackedRoundTrips(PackedMode, .{ .mode = .write }, .{});
    try expectPackedRoundTrips(PackedOuter, .{ .inner = .{ .mode = .read }, .extra = 9 }, .{ .extra = 15 });
    try expectPackedRoundTrips(PackedSmall, .{ .a = 1, .b = 3 }, .{});
    // A negative backing value keeps its sign.
    try expectPackedRoundTrips(PackedSigned, .{ .low = 0xffff, .high = -3 }, .{ .high = -32768 });
    try expectPackedRoundTrips(PackedNegative, .{ .a = -4 }, .{ .a = 3 });
}

test "a packed struct is written as the integer it holds, and nothing else" {
    const Packed = struct { flags: PackedFlags, signed: PackedSigned, many: []const PackedSigned, maybe: ?PackedFlags };
    const Plain = struct { flags: u8, signed: i32, many: []const i32, maybe: ?u8 };
    const value: PackedFlags = .{ .read = true, .write = true, .level = 5 };
    const bits: u8 = @backingInt(value);
    try std.testing.expectEqual(@as(u8, 0b10111), bits);
    const signed: PackedSigned = .{ .low = 4, .high = -1 };
    const list = [_]PackedSigned{ signed, .{}, .{ .low = 9 } };
    const ints = [_]i32{ @backingInt(list[0]), 0, 9 };
    try std.testing.expect(ints[0] < 0);
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var packed_out: std.Io.Writer.Allocating = .init(allocator);
        defer packed_out.deinit();
        var plain_out: std.Io.Writer.Allocating = .init(allocator);
        defer plain_out.deinit();
        // TOML has no null, so its optional is present.
        try zerde.serializeWith(Format, &packed_out.writer, Packed{ .flags = value, .signed = signed, .many = &list, .maybe = value }, .{}, .{});
        try zerde.serializeWith(Format, &plain_out.writer, Plain{ .flags = bits, .signed = ints[0], .many = &ints, .maybe = bits }, .{}, .{});
        try std.testing.expectEqualSlices(u8, plain_out.written(), packed_out.written());
    }
    // rename_all renames the field that holds it, and there is no `_` member left to rename.
    try expectJsonText("{\"Flags\":23}", struct { flags: PackedFlags }{ .flags = value }, .{ .rename_all = .PascalCase }, .{});
}

test "a packed struct that names a pattern the type does not define is refused, in each place it is read" {
    const Flag = struct { flags: PackedFlags };
    const Moded = struct { m: PackedMode };
    const Outer = struct { o: PackedOuter };
    const Small = struct { s: PackedSmall };
    // A set padding bit; a number too wide for the backing integer is an overflow, not an undefined pattern.
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Flag, allocator, "{\"flags\":32}"));
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Flag, allocator, "{\"flags\":128}"));
    try std.testing.expectError(error.IntegerOverflow, zerde.json.parseSlice(Flag, allocator, "{\"flags\":256}"));
    try std.testing.expectError(error.IntegerOverflow, zerde.json.parseSlice(Small, allocator, "{\"s\":32}"));
    try std.testing.expectEqual(@as(u8, 3), (try zerde.json.parseSlice(Flag, allocator, "{\"flags\":13}")).flags.level);
    // An exhaustive enum field whose bits name no tag, alone and inside a nested packed struct (field by field).
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Moded, allocator, "{\"m\":3}"));
    try std.testing.expectEqual(Access.write, (try zerde.json.parseSlice(Moded, allocator, "{\"m\":2}")).m.mode);
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Outer, allocator, "{\"o\":3}"));
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Outer, allocator, "{\"o\":4}"));
    try std.testing.expectEqual(@as(u4, 15), (try zerde.json.parseSlice(Outer, allocator, "{\"o\":242}")).o.extra);
    // An object where the integer is due.
    try std.testing.expectError(error.InvalidNumber, zerde.json.parseSlice(Flag, allocator, "{\"flags\":{\"read\":true}}"));
    try std.testing.expectError(error.InvalidNumber, zerde.json.parseSlice(struct { flags: u8 }, allocator, "{\"flags\":{\"read\":true}}"));
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSlice(Flag, allocator, &.{ 0xa1, 0x65, 'f', 'l', 'a', 'g', 's', 0xa0 }));
    // The same in CBOR, MessagePack and BSON, which read the integer by their own rules.
    try std.testing.expectError(error.InvalidValue, zerde.cbor.parseSlice(Flag, allocator, &.{ 0xa1, 0x65, 'f', 'l', 'a', 'g', 's', 0x18, 0x20 }));
    try std.testing.expectError(error.InvalidValue, zerde.msgpack.parseSlice(Flag, allocator, &.{ 0x81, 0xa5, 'f', 'l', 'a', 'g', 's', 0x20 }));
}

test "a packed struct is refused in a resumable read, and a resumable write is the whole write" {
    const Flag = struct {
        flags: PackedFlags,
        mode: PackedMode,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const strict_read = .{ .mode = zerde.cbor.Mode.strict };
    try expectChunked(Flag, .{}, strict_read, .{ .flags = .{ .write = true, .level = 6 }, .mode = .{ .mode = .read } });
    try expectWindows(zerde.cbor, Flag, .{ .flags = .{ .write = true, .level = 6 }, .mode = .{ .mode = .read } }, .{}, .{ .deterministic = true });
    try expectWindows(zerde.json, Flag, .{ .flags = .{ .write = true, .level = 6 }, .mode = .{ .mode = .read } }, .{}, .{});
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const bad_padding = [_]u8{ 0xa2, 0x64, 'm', 'o', 'd', 'e', 0x00, 0x65, 'f', 'l', 'a', 'g', 's', 0x18, 0x20 };
    const bad_tag = [_]u8{ 0xa2, 0x64, 'm', 'o', 'd', 'e', 0x03, 0x65, 'f', 'l', 'a', 'g', 's', 0x00 };
    try std.testing.expectError(error.InvalidValue, readInChunks(Flag, .{}, strict_read, arena_state.allocator(), &bad_padding, &.{ 9, 14 }));
    try std.testing.expectError(error.InvalidValue, readInChunks(Flag, .{}, strict_read, arena_state.allocator(), &bad_tag, &.{ 3, 8 }));
}

const PackedChecked = packed struct(u8) {
    low: u4,
    high: u4,
    pub fn check(self: PackedChecked) !void {
        if (self.low > self.high) return error.LowAboveHigh;
    }
};

const PackedHooked = packed struct(u8) {
    value: u8,

    /// Written as `[value]`, so the integer form cannot be what is on the wire.
    pub fn zerdeEncode(self: PackedHooked, encoder: anytype) anyerror!void {
        try encoder.beginArray(1);
        try encoder.writeInt(self.value);
        try encoder.endArray();
    }

    pub fn zerdeDecode(_: std.mem.Allocator, reader: anytype) anyerror!PackedHooked {
        if (((try reader.next()) orelse return error.UnexpectedEndOfInput) != .array_begin) return error.UnexpectedType;
        const value: u8 = switch ((try reader.next()) orelse return error.UnexpectedEndOfInput) {
            .integer => |n| std.math.cast(u8, n) orelse return error.IntegerOverflow,
            else => return error.UnexpectedType,
        };
        if (((try reader.next()) orelse return error.UnexpectedEndOfInput) != .array_end) return error.LengthMismatch;
        return .{ .value = value };
    }
};

test "a packed struct with a check is checked on every read, and one with hooks keeps them" {
    const Doc = struct {
        range: PackedChecked,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const ok = try zerde.json.parseSlice(Doc, allocator, "{\"range\":33}");
    try std.testing.expectEqual(@as(u4, 2), ok.range.high);
    try std.testing.expectError(error.LowAboveHigh, zerde.json.parseSlice(Doc, allocator, "{\"range\":18}"));
    // Resumable.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const strict_read = .{ .mode = zerde.cbor.Mode.strict };
    try std.testing.expectError(error.LowAboveHigh, readInChunks(Doc, .{}, strict_read, arena_state.allocator(), &.{ 0xa1, 0x65, 'r', 'a', 'n', 'g', 'e', 0x12 }, &.{}));
    // Wire: the decode, and the check of a value that came from outside.
    var region: Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(&region.bytes);
    try std.testing.expectError(error.LowAboveHigh, wire.decode(zerde.json, Doc, &arena, region.base(), "{\"range\":18}", .{}, .{}));
    const sink: wire.WireSink = .{ .base = 0, .memory = region.memory(), .arena = &arena };
    try std.testing.expectError(error.LowAboveHigh, sink.check(PackedChecked, arena.allocator(), &@as(u8, 0x12)));
    try sink.check(PackedChecked, arena.allocator(), &@as(u8, 0x21));
    // A hook wins over the integer form.
    const Hooks = struct { h: PackedHooked };
    try expectJsonText("{\"h\":[1]}", Hooks{ .h = .{ .value = 1 } }, .{}, .{});
    const back = try zerde.json.parseSlice(Hooks, allocator, "{\"h\":[3]}");
    try std.testing.expectEqual(@as(u8, 3), back.h.value);
    try std.testing.expectError(error.UnexpectedType, zerde.json.parseSlice(Hooks, allocator, "{\"h\":3}"));
}

test "a packed struct on the wire is its backing integer, widened, and fromWire refuses what the type does not define" {
    try std.testing.expect(wire.Wire(PackedFlags) == u8);
    try std.testing.expect(wire.Wire(PackedSmall) == u8);
    try std.testing.expect(wire.Wire(PackedSigned) == i32);
    try std.testing.expect(wire.Wire(PackedNegative) == i8);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var region: Region = .{};
    const memory = region.memory();
    const flags: PackedFlags = .{ .read = true, .level = 6 };
    const as_wire = try wire.toWire(PackedFlags, arena_state.allocator(), region.base(), flags);
    try std.testing.expectEqual(@as(u8, @backingInt(flags)), as_wire);
    try std.testing.expectEqual(flags, try wire.fromWire(PackedFlags, null, arena_state.allocator(), memory, as_wire));
    // A set padding bit, an exhaustive enum's unnamed pattern, the same one nested.
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedFlags, null, arena_state.allocator(), memory, 0x20));
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedMode, null, arena_state.allocator(), memory, 3));
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedOuter, null, arena_state.allocator(), memory, 3));
    // A wire integer outside the backing integer: u3 with a bit above bit 2, and i3 with -5.
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedSmall, null, arena_state.allocator(), memory, 0x20));
    try std.testing.expectEqual(PackedSmall{ .a = 1, .b = 3 }, try wire.fromWire(PackedSmall, null, arena_state.allocator(), memory, 7));
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedNegative, null, arena_state.allocator(), memory, -5));
    try std.testing.expectEqual(PackedNegative{ .a = -4 }, try wire.fromWire(PackedNegative, null, arena_state.allocator(), memory, -4));
    // A negative backing value through the wire and back.
    const negative: PackedSigned = .{ .low = 1, .high = -2 };
    const negative_wire = try wire.toWire(PackedSigned, arena_state.allocator(), region.base(), negative);
    try std.testing.expect(negative_wire < 0);
    try std.testing.expectEqual(negative, try wire.fromWire(PackedSigned, null, arena_state.allocator(), memory, negative_wire));
}

test "a packed struct decodes into the wire layout in every wire format and in a resumable decode" {
    const Doc = struct {
        flags: PackedFlags,
        signed: PackedSigned,
        many: []const PackedFlags,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 16, .max_items = 16 };
    const value: Doc = .{ .flags = .{ .write = true, .level = 3 }, .signed = .{ .high = -9 }, .many = &.{ .{ .read = true }, .{ .level = 7 } } };
    _ = try expectWireChunks(Doc, .{}, read, value);
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const write_cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
        try zerde.serializeWith(Format, &out.writer, value, .{}, write_cfg);
        var region: Region = .{};
        const len = out.written().len;
        @memcpy(region.bytes[0..len], out.written());
        var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
        const cfg = if (Format == zerde.cbor) read else .{ .max_string_len = 16, .max_items = 16 };
        const decoded = try wire.decode(Format, Doc, &arena, region.base(), region.bytes[0..len], .{}, cfg);
        try std.testing.expectEqual(@as(u8, @backingInt(value.flags)), decoded.flags);
        try std.testing.expectEqual(@as(i32, @backingInt(value.signed)), decoded.signed);
        var back_arena = std.heap.ArenaAllocator.init(allocator);
        defer back_arena.deinit();
        const back = try wire.fromWire(Doc, null, back_arena.allocator(), region.memory(), decoded);
        try std.testing.expectEqualDeep(value, back);
        // And written again from the wire layout: the same bytes.
        var again: std.Io.Writer.Allocating = .init(allocator);
        defer again.deinit();
        var scratch: [1024]u8 = undefined;
        var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
        try wire.encode(Format, Doc, &scratch_arena, region.memory(), decoded, &again.writer, .{}, write_cfg, cfg);
        try std.testing.expectEqualSlices(u8, out.written(), again.written());
    }
}

test "a packed struct has its own reflection kind and no members, and a region the size of the integer's" {
    try std.testing.expectEqual(zerde.reflect.Kind.@"packed", zerde.reflect.kindOf(PackedFlags));
    try std.testing.expect(zerde.reflect.backing(PackedFlags) == u8);
    try std.testing.expect(zerde.reflect.backing(PackedSigned) == i32);
    const info = comptime zerde.reflect.fields(struct { f: PackedFlags }, .{});
    try std.testing.expectEqual(zerde.reflect.Kind.@"packed", info[0].kind);
    const node = comptime wire.describe(struct { f: PackedFlags, g: PackedSigned }, .{});
    try std.testing.expectEqual(zerde.reflect.Kind.@"packed", node.members[0].node.kind);
    try std.testing.expectEqual(@as(usize, 1), node.members[0].node.size);
    try std.testing.expectEqual(@as(usize, 4), node.members[1].node.size);
    // A type that holds a packed struct costs what the same type with an integer costs.
    const limits = .{ .deny_unknown_fields = true, .fields = .{ .list = .{ .max_len = 4 } } };
    const WithPacked = struct {
        f: PackedFlags,
        list: []const PackedSigned,
        pub const serde = limits;
    };
    const WithInt = struct {
        f: u8,
        list: []const i32,
        pub const serde = limits;
    };
    const read = .{ .max_string_len = 8, .max_items = 32 };
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        const packed_sizes = comptime wire.regionSizes(Format, WithPacked, .{}, read);
        const int_sizes = comptime wire.regionSizes(Format, WithInt, .{}, read);
        try std.testing.expectEqual(int_sizes, packed_sizes);
    }
    try std.testing.expectEqual(@sizeOf(wire.Wire(WithInt)), @sizeOf(wire.Wire(WithPacked)));
}

test "a packed struct costs a resumable read and write what an integer costs: no frames, no key length" {
    const Long = packed struct(u8) { a_field_with_a_rather_long_name: u4 = 0, another_long_field_name: u4 = 0 };
    const WithPacked = struct {
        one: Long,
        many: []const PackedSigned,
        maybe: ?Long = null,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const WithInt = struct {
        one: u8,
        many: []const i32,
        maybe: ?u8 = null,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 8 };
    try std.testing.expectEqual(@sizeOf(zerde.resumable.Decoder(WithInt, .{}, read)), @sizeOf(zerde.resumable.Decoder(WithPacked, .{}, read)));
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        try std.testing.expectEqual(
            zerde.resumable.Writer(Format, WithInt, .{}, .{}).min_window,
            zerde.resumable.Writer(Format, WithPacked, .{}, .{}).min_window,
        );
    }
}

// ---- the arena a `check` needs --------------------------------------------------------------------------------

const CheckedLine = struct {
    name: []const u8,
    n: u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 } } };
};

/// A list whose typed element (24 bytes) is twice its wire element (12), so the rebuild of a `check` is the larger part of the arena.
const CheckedRows = struct {
    rows: []const CheckedLine,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 64 } } };
    pub fn check(self: CheckedRows) !void {
        for (self.rows) |row| if (row.n == 0) return error.EmptyRow;
    }
};

fn checkedRows(count: usize) [64]CheckedLine {
    var rows: [64]CheckedLine = undefined;
    for (&rows, 0..) |*row, index| row.* = .{ .name = "row", .n = if (index < count) @intCast(index + 1) else 0 };
    return rows;
}

/// The bytes a region must hold for a read that used `used` of it and then rebuilt `rows` typed elements for its `check`.
fn checkPeak(used: usize, rows: usize) usize {
    return std.mem.alignForward(usize, used, @alignOf(CheckedLine)) + rows * @sizeOf(CheckedLine);
}

test "the output region holds the rebuild a check needs, and no less than the read and the rebuild take" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    try std.testing.expect(@sizeOf(wire.Wire(CheckedLine)) * 2 == @sizeOf(CheckedLine));
    const rows = checkedRows(64);
    const value: CheckedRows = .{ .rows = &rows };
    const cbor_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 500 };
    const json_read = .{ .max_string_len = 8, .max_items = 500 };
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        const read = if (Format == zerde.cbor) cbor_read else json_read;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, value, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const sizes = comptime wire.regionSizes(Format, CheckedRows, .{}, read);
        // The input first, then the output region at an aligned address: every span is an offset into this one buffer.
        var region: Region = .{};
        const input = region.bytes[0..out.written().len];
        @memcpy(input, out.written());
        const output = region.bytes[std.mem.alignForward(usize, input.len, 16)..];
        var scratch: [1024]u8 = undefined;
        const decoded = try wire.decodeInto(Format, CheckedRows, output[0..sizes.output], scratch[0..sizes.scratch], region.base(), input, .{}, read);
        // The rebuild of all 64 rows follows the read, in the same region.
        const peak = checkPeak(decoded.used, 64);
        try std.testing.expect(peak <= sizes.output);
        // Without the rebuild's term the region is smaller than the peak: the read's own bytes and the slack are not enough.
        try std.testing.expect(decoded.used + 256 < peak);
        _ = try wire.decodeInto(Format, CheckedRows, output[0..peak], scratch[0..sizes.scratch], region.base(), input, .{}, read);
        try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, CheckedRows, output[0 .. peak - 1], scratch[0..sizes.scratch], region.base(), input, .{}, read));
        // `decode` into one arena: the sum of the two regions is enough.
        const total = comptime wire.maxArenaSize(Format, CheckedRows, .{}, read);
        try std.testing.expectEqual(sizes.output + sizes.scratch, total);
        var arena = std.heap.FixedBufferAllocator.init(output[0..total]);
        _ = try wire.decode(Format, CheckedRows, &arena, region.base(), input, .{}, read);
        // A check that fails is refused.
        const rejecting = checkedRows(63);
        out.clearRetainingCapacity();
        try zerde.serializeWith(Format, &out.writer, CheckedRows{ .rows = &rejecting }, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const bad_input = region.bytes[0..out.written().len];
        const bad_output = region.bytes[std.mem.alignForward(usize, bad_input.len, 16)..];
        @memcpy(bad_input, out.written());
        try std.testing.expectError(error.EmptyRow, wire.decodeInto(Format, CheckedRows, bad_output[0..sizes.output], scratch[0..sizes.scratch], region.base(), bad_input, .{}, read));
    }
}

test "the resumable regions hold the rebuild a check needs, at every cut of the input" {
    const rows = checkedRows(64);
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 500 };
    const sizes = comptime wire.resumableRegionSizes(CheckedRows, .{}, read);
    const input = try deterministicBytes(CheckedRows, .{}, .{ .rows = &rows });
    defer allocator.free(input);
    var region: Region = .{};
    var peak: usize = 0;
    for (0..input.len + 1) |cut| {
        var decoder: wire.Resumable(CheckedRows, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        peak = checkPeak(decoded.used, 64);
        try std.testing.expect(peak <= sizes.output);
    }
    try std.testing.expect(sizes.output < peak + 256 + 12 * 64);
    // In a region of the peak the decode succeeds, and one byte less is refused, at any cut.
    var decoder: wire.Resumable(CheckedRows, .{}, read) = undefined;
    decoder.init(region.bytes[0..peak], region.base());
    _ = try decoder.feed(input);
    _ = try decoder.finish();
    decoder.init(region.bytes[0 .. peak - 1], region.base());
    try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
    // And the stream form, where the strings stay in the stream: its struct holds text, so it has no check here, but the sizes of a
    // type without one are the lists, as before.
    const bare = comptime wire.streamRegionSizes(struct {
        rows: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 64 } } };
    }, .{}, read);
    try std.testing.expect(bare.output < 64 * 4 + 3 + 256 + 1);
}

const CheckedRaw = struct {
    raw: zerde.cbor.Raw,
    labels: zerde.SortedMap(u8),
    count: u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 }, .labels = .{ .max_len = 4 } } };
    pub fn check(self: CheckedRaw) !void {
        // The item's own bytes, and the keys, which are copied into the output.
        if (!std.mem.eql(u8, self.raw.bytes, &.{ 0x82, 0x01, 0x02 })) return error.RawNotSeen;
        if (self.labels.entries.len != 2) return error.KeysNotSeen;
        if (!std.mem.eql(u8, self.labels.entries[0].key, "a") or !std.mem.eql(u8, self.labels.entries[1].key, "bb")) return error.KeysNotSeen;
    }
};

test "a check that reads only a Raw and a sorted map's keys works where the strings stay in the stream" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 50, .max_input_bytes = 200 };
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "bb", .value = 2 } };
    const input = try deterministicBytes(CheckedRaw, .{}, .{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0x02 } }, .labels = .{ .entries = &entries }, .count = 3 });
    defer allocator.free(input);
    const sizes = comptime wire.streamRegionSizes(CheckedRaw, .{}, read);
    var region: Region = .{};
    for (0..input.len + 1) |cut| {
        var decoder: wire.StreamResumable(CheckedRaw, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expectEqual(@as(u32, 3), decoded.value.count);
    }
    // The same bytes with a key the check does not expect: the check does see them.
    var wrong = try allocator.dupe(u8, input);
    defer allocator.free(wrong);
    const at = std.mem.indexOf(u8, wrong, "bb").?;
    wrong[at + 1] = 'c';
    var decoder: wire.StreamResumable(CheckedRaw, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.KeysNotSeen, decoder.feed(wrong));
}

const CheckedPlain = struct {
    rows: []const CheckedLine,
    pub const serde = CheckedRows.serde;
};

/// `C` in each place a struct can be below the root of a type: a field, a list element, an optional, an array element, a union
/// payload and a sorted map's value.
fn CheckedBelow(comptime C: type) [6]type {
    const base = .{ .deny_unknown_fields = true };
    const Choice = union(enum) { a: C, b: u8 };
    return .{
        struct {
            held: C,
            pub const serde = base;
        },
        struct {
            held: []const C,
            pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .held = .{ .max_len = 2 } } };
        },
        struct {
            held: ?C,
            pub const serde = base;
        },
        struct {
            held: [2]C,
            pub const serde = base;
        },
        struct {
            held: Choice,
            pub const serde = base;
        },
        struct {
            held: zerde.SortedMap(C),
            pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .held = .{ .max_len = 2 } } };
        },
    };
}

test "the rebuild of a check is counted wherever the struct that declares it is" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 500 };
    // 64 typed rows of 24 bytes, in an allocation that may need up to 7 bytes of padding.
    const rebuild = 64 * @sizeOf(CheckedLine) + @alignOf(CheckedLine) - 1;
    const checked = comptime CheckedBelow(CheckedRows);
    const plain = comptime CheckedBelow(CheckedPlain);
    inline for (checked, plain) |With, Without| {
        const with = comptime wire.regionSizes(zerde.cbor, With, .{}, read);
        const without = comptime wire.regionSizes(zerde.cbor, Without, .{}, read);
        try std.testing.expectEqual(without.output + rebuild, with.output);
        try std.testing.expectEqual(without.scratch, with.scratch);
        const resumable_with = comptime wire.resumableRegionSizes(With, .{}, read);
        const resumable_without = comptime wire.resumableRegionSizes(Without, .{}, read);
        try std.testing.expectEqual(resumable_without.output + rebuild, resumable_with.output);
    }
    // The largest rebuild bounds them all: two checks in one type cost the larger, not the sum.
    const Two = struct {
        first: CheckedRows,
        second: CheckedRows,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const TwoPlain = struct {
        first: CheckedPlain,
        second: CheckedPlain,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try std.testing.expectEqual(
        comptime wire.regionSizes(zerde.cbor, TwoPlain, .{}, read).output + rebuild,
        comptime wire.regionSizes(zerde.cbor, Two, .{}, read).output,
    );
}

const RebuildTags = struct {
    tags: []const []const u8,
    nums: []const u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .tags = .{ .max_len = 3, .elem = .{ .max_len = 8 } }, .nums = .{ .max_len = 4 } } };
};

const rebuild_serde = .{ .deny_unknown_fields = true, .fields = .{ .groups = .{ .max_len = 4 }, .labels = .{ .max_len = 2 } } };
const RebuildChoice = union(enum) { a: RebuildTags, b: RebuildTags, c: u8 };

const RebuildChecked = struct {
    groups: []const RebuildTags,
    opt: ?RebuildTags,
    pair: [2]RebuildTags,
    choice: RebuildChoice,
    labels: zerde.SortedMap(RebuildTags),
    pub const serde = rebuild_serde;
    pub fn check(self: RebuildChecked) !void {
        _ = self;
    }
};

const RebuildPlain = struct {
    groups: []const RebuildTags,
    opt: ?RebuildTags,
    pair: [2]RebuildTags,
    choice: RebuildChoice,
    labels: zerde.SortedMap(RebuildTags),
    pub const serde = rebuild_serde;
};

test "the rebuild of a check follows the typed layout of everything below the struct: lists in lists, arrays, optionals, unions and maps" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 500 };
    const with = comptime wire.regionSizes(zerde.cbor, RebuildChecked, .{}, read);
    const without = comptime wire.regionSizes(zerde.cbor, RebuildPlain, .{}, read);
    // A list of text is a list of 16-byte slices that is rebuilt (3 of them); a list of u32 is not (it aliases).
    const tags = 3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1;
    const groups = 4 * @sizeOf(RebuildTags) + @alignOf(RebuildTags) - 1 + 4 * tags;
    const entry = 2 * @sizeOf(zerde.SortedMap(RebuildTags).Entry) + @alignOf(zerde.SortedMap(RebuildTags).Entry) - 1 + 2 * tags;
    // The groups, the optional, the two array elements, the union's payload (the most of its variants) and the map.
    try std.testing.expectEqual(groups + tags + 2 * tags + tags + entry, with.output - without.output);
    // A list that draws on the shared budget: each item takes its element and its padding.
    const Unbounded = struct {
        rows: []const CheckedLine,
        pub const serde = .{ .deny_unknown_fields = true };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const UnboundedPlain = struct {
        rows: []const CheckedLine,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const small = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 10 };
    try std.testing.expectEqual(
        10 * (@sizeOf(CheckedLine) + @alignOf(CheckedLine)),
        comptime wire.regionSizes(zerde.cbor, Unbounded, .{}, small).output - wire.regionSizes(zerde.cbor, UnboundedPlain, .{}, small).output,
    );
    // A type that recurses through a list is charged down to `max_depth`, a list at depth 1, 3 and 5 here: the innermost is 2 rows
    // of 16 bytes, and each list above holds two of the rows below it.
    const Tree = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const TreePlain = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
    };
    const shallow = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 100, .max_depth = 5 };
    const level = 2 * @sizeOf(Tree) + @alignOf(Tree) - 1;
    try std.testing.expectEqual(
        level + 2 * (level + 2 * level),
        comptime wire.regionSizes(zerde.cbor, Tree, .{}, shallow).output - wire.regionSizes(zerde.cbor, TreePlain, .{}, shallow).output,
    );
}

// ---- the arena of `encode` -------------------------------------------------------------------------------------

const EncPair = struct { a: u8, b: u8 };

/// Lists of lists of non-scalar elements, each list with a bound of its own.
const EncSet = struct {
    rows: []const []const EncPair,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 4, .elem = .{ .max_len = 4 } } } };
};

const enc_read = .{ .max_string_len = 8, .max_items = 100 };

/// A wire value of `EncSet` built in `region`: `rows` spans, each naming one array of `per_row` pairs (the same array, so they alias).
fn aliasedSet(region: *Region, arena: *std.heap.FixedBufferAllocator, rows: u32, per_row: u32) !wire.Wire(EncSet) {
    const pairs = try arena.allocator().alloc(wire.Wire(EncPair), per_row);
    for (pairs, 0..) |*pair, index| pair.* = .{ .a = @intCast(index), .b = 9 };
    const inner = try wire.spanOf(region.base(), std.mem.sliceAsBytes(pairs));
    const spans = try arena.allocator().alloc(wire.Span, rows);
    for (spans) |*span| span.* = .{ .offset = inner.offset, .len = per_row };
    const outer = try wire.spanOf(region.base(), std.mem.sliceAsBytes(spans));
    return .{ .rows = .{ .offset = outer.offset, .len = rows } };
}

/// What `fromWire` takes of an arena to rebuild `w` under the limits of `read`: its peak.
fn rebuildPeak(comptime T: type, comptime Format: type, comptime read: anytype, memory: wire.Memory, w: wire.Wire(T)) !usize {
    var bytes: [8192]u8 align(16) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    _ = try wire.fromWire(T, wire.Limited(Format, .{}, read), arena.allocator(), memory, w);
    return arena.end_index;
}

test "encode takes no more of its arena than encodeArenaSize, and fails one byte short of what it takes" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    // Four rows of four pairs, as the bounds allow, built from typed values.
    const row = [_]EncPair{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 }, .{ .a = 5, .b = 6 }, .{ .a = 7, .b = 8 } };
    const value: EncSet = .{ .rows = &.{ &row, &row, &row, &row } };
    const w = try wire.toWire(EncSet, build.allocator(), region.base(), value);
    const mem = region.memory();
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        expected.clearRetainingCapacity();
        try zerde.serializeWith(Format, &expected.writer, value, .{}, .{});
        const bound = comptime wire.encodeArenaSize(Format, EncSet, .{}, enc_read);
        // The array of four slices (16 bytes each, 8-aligned), and the four arrays of four pairs of 2 bytes.
        const slices = 4 * @sizeOf([]const EncPair);
        const pairs = 4 * (4 * @sizeOf(EncPair));
        try std.testing.expectEqual(slices + @alignOf([]const EncPair) - 1 + pairs, bound);
        const peak = try rebuildPeak(EncSet, Format, enc_read, mem, w);
        try std.testing.expectEqual(slices + pairs, peak);
        const spare = region.bytes[4096..][0..8192];
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var exact = std.heap.FixedBufferAllocator.init(spare[0..peak]);
        try wire.encode(Format, EncSet, &exact, mem, w, &out.writer, .{}, .{}, enc_read);
        try std.testing.expectEqualSlices(u8, expected.written(), out.written());
        try std.testing.expectEqual(@as(usize, 0), exact.end_index);
        var short = std.heap.FixedBufferAllocator.init(spare[0 .. peak - 1]);
        out.clearRetainingCapacity();
        try std.testing.expectError(error.OutOfMemory, wire.encode(Format, EncSet, &short, mem, w, &out.writer, .{}, .{}, enc_read));
        // Nothing is written before the rebuild is whole.
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
    }
}

test "encode refuses a wire value that the limits of the read would not build" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..8192]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A list longer than its max_len, the outer one and an inner one.
    const long_inner = try aliasedSet(&region, &build, 1, 5);
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, EncSet, &spare, mem, long_inner, &out.writer, .{}, .{}, enc_read));
    const long_outer = try aliasedSet(&region, &build, 5, 1);
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, EncSet, &spare, mem, long_outer, &out.writer, .{}, .{}, enc_read));
    // A rebuild without the limits takes them, as a read of an unbounded type would.
    var plain: [8192]u8 = undefined;
    var plain_arena = std.heap.FixedBufferAllocator.init(&plain);
    try std.testing.expectEqual(@as(usize, 5), (try wire.fromWire(EncSet, null, plain_arena.allocator(), mem, long_outer)).rows.len);
    // Spans that alias: 4 rows naming one array of 4 pairs rebuild 4 + 16 elements, though the wire value holds 4 stored.
    const aliased = try aliasedSet(&region, &build, 4, 4);
    const tight = .{ .max_string_len = 8, .max_items = 19 };
    try std.testing.expectError(error.TooManyItems, wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, tight));
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, enc_read);
    out.clearRetainingCapacity();
    const exactly = .{ .max_string_len = 8, .max_items = 20 };
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, exactly);
    // The depth is given back as each container closes: 4 rows of 4 pairs are 4 levels, whatever their number.
    out.clearRetainingCapacity();
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, .{ .max_items = 100, .max_depth = 4 });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, .{ .max_items = 100, .max_depth = 3 }));
    // The arena is put back after a refusal.
    try std.testing.expectEqual(@as(usize, 0), spare.end_index);
}

const EncNode = struct {
    kids: []const EncNode,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 1 } } };
};

/// A chain of `count` nodes in `region`, the last with no kids.
fn nodeChain(region: *Region, arena: *std.heap.FixedBufferAllocator, count: usize) !wire.Wire(EncNode) {
    var next: wire.Wire(EncNode) = .{ .kids = .{ .offset = 0, .len = 0 } };
    for (1..count) |_| {
        const node = try arena.allocator().alloc(wire.Wire(EncNode), 1);
        node[0] = next;
        const span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(node));
        next = .{ .kids = .{ .offset = span.offset, .len = 1 } };
    }
    return next;
}

test "encode refuses nesting past max_depth with the format's own error, also for a span that names its own container" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..16384]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A node is a struct and its list of kids: two containers. Four nodes fit 8 levels, five do not; the root counts as the first.
    const four = try nodeChain(&region, &build, 4);
    const five = try nodeChain(&region, &build, 5);
    const eight = .{ .max_depth = 8 };
    try wire.encode(zerde.json, EncNode, &spare, mem, four, &out.writer, .{}, .{}, eight);
    try std.testing.expectEqualStrings("{\"kids\":[{\"kids\":[{\"kids\":[{\"kids\":[]}]}]}]}", out.written());
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncNode, &spare, mem, five, &out.writer, .{}, .{}, eight));
    try std.testing.expectError(error.CborNestingTooDeep, wire.encode(zerde.cbor, EncNode, &spare, mem, five, &out.writer, .{}, .{}, eight));
    try std.testing.expectEqual(@as(usize, 0), spare.end_index);
    // The same nesting is where a read stops: four nodes of JSON read at 8 levels, five do not.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"kids\":[{\"kids\":[{\"kids\":[{\"kids\":[]}]}]}]}");
    const text = json.written();
    @memcpy(region.bytes[8192..][0..text.len], text);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[16384..][0..8192]);
    _ = try wire.decode(zerde.json, EncNode, &arena, region.base(), region.bytes[8192..][0..text.len], .{}, .{ .max_depth = 8 });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.decode(zerde.json, EncNode, &arena, region.base(), region.bytes[8192..][0..text.len], .{}, .{ .max_depth = 7 }));
    // A node whose kids are the array that holds it: the recursion ends at the limit, at the default and at a small one.
    const self_array = try build.allocator().alloc(wire.Wire(EncNode), 1);
    const self_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(self_array));
    self_array[0] = .{ .kids = .{ .offset = self_span.offset, .len = 1 } };
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncNode, &spare, mem, self_array[0], &out.writer, .{}, .{}, .{}));
    try std.testing.expectError(error.CborNestingTooDeep, wire.encode(zerde.cbor, EncNode, &spare, mem, self_array[0], &out.writer, .{}, .{}, .{ .max_depth = 3 }));
    // A sorted map is one container, and its entries are not: the struct, the map and the inner map are 3 levels, as a read counts them.
    const Nested = struct {
        m: zerde.SortedMap(zerde.SortedMap(u8)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2, .elem = .{ .max_len = 2 } } } };
    };
    const maps = "{\"m\":{\"a\":{\"x\":1}}}";
    @memcpy(region.bytes[8192..][0..maps.len], maps);
    arena.reset();
    const decoded = try wire.decode(zerde.json, Nested, &arena, region.base(), region.bytes[8192..][0..maps.len], .{}, .{ .max_depth = 3, .max_items = 20 });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.decode(zerde.json, Nested, &arena, region.base(), region.bytes[8192..][0..maps.len], .{}, .{ .max_depth = 2, .max_items = 20 }));
    out.clearRetainingCapacity();
    try wire.encode(zerde.json, Nested, &spare, mem, decoded, &out.writer, .{}, .{}, .{ .max_depth = 3, .max_items = 20 });
    try std.testing.expectEqualStrings(maps, out.written());
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Nested, &spare, mem, decoded, &out.writer, .{}, .{}, .{ .max_depth = 2, .max_items = 20 }));
}

test "a scalar list needs no bound for encode, and is held to its max_len" {
    const Scalars = struct {
        xs: []const u32,
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 2 } } };
    };
    // The scalar list aliases and costs nothing; the list of text is rebuilt (two slices of 16 bytes) and has a bound.
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf([]const u8) + @alignOf([]const u8) - 1), comptime wire.encodeArenaSize(zerde.json, Scalars, .{}, .{}));
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    // Everything a span names is in the region.
    const xs = try build.allocator().dupe(u32, &.{ 1, 2, 3 });
    const names = [_][]const u8{ try build.allocator().dupe(u8, "a"), try build.allocator().dupe(u8, "b") };
    const w = try wire.toWire(Scalars, build.allocator(), region.base(), .{ .xs = xs, .names = &names });
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..1024]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{});
    try std.testing.expectEqualStrings("{\"xs\":[1,2,3],\"names\":[\"a\",\"b\"]}", out.written());
    // The scalar list is not rebuilt, so it is not counted: the two names fill a budget of two.
    try wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{ .max_items = 2 });
    try std.testing.expectError(error.TooManyItems, wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{ .max_items = 1 }));
    var long = w;
    long.names.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Scalars, &spare, region.memory(), long, &out.writer, .{}, .{}, .{}));
    // A scalar list is held to its max_len as well.
    const Capped = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 2 } } };
    };
    const capped = try wire.toWire(Capped, build.allocator(), region.base(), .{ .xs = xs });
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Capped, &spare, region.memory(), capped, &out.writer, .{}, .{}, .{}));
}

const DepthLeaf = struct {
    names: []const []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 3 } } };
};

const DepthLeafChecked = struct {
    names: []const []const u8,
    pub const serde = DepthLeaf.serde;
    pub fn check(self: DepthLeafChecked) !void {
        _ = self;
    }
};

test "a sorted map is one level for the sizes too: what is below it within max_depth is counted" {
    // The root, the map, the checked struct: three levels. The list of text in it is not a container.
    const Checked = struct {
        m: zerde.SortedMap(DepthLeafChecked),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 1 } } };
    };
    const Plain = struct {
        m: zerde.SortedMap(DepthLeaf),
        pub const serde = Checked.serde;
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 100, .max_depth = 3 };
    try std.testing.expectEqual(
        3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1,
        comptime wire.regionSizes(zerde.cbor, Checked, .{}, read).output - wire.regionSizes(zerde.cbor, Plain, .{}, read).output,
    );
    // The arena of encode holds the list of text below two maps, at the fifth level: the root, two maps, the struct and its list.
    const Deep = struct {
        m: zerde.SortedMap(zerde.SortedMap(DepthLeaf)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 1, .elem = .{ .max_len = 1 } } } };
    };
    const text = "{\"m\":{\"a\":{\"b\":{\"names\":[\"x\",\"y\",\"z\"]}}}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..text.len], text);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[256..][0..4096]);
    const cfg = .{ .max_string_len = 8, .max_items = 40, .max_depth = 5 };
    const decoded = try wire.decode(zerde.json, Deep, &arena, region.base(), region.bytes[0..text.len], .{}, cfg);
    const peak = try rebuildPeak(Deep, zerde.json, cfg, region.memory(), decoded);
    try std.testing.expect(peak >= 3 * @sizeOf([]const u8));
    // One entry in each map, and the bounds of the field reach the entries of the map inside (its `elem`): all of it is counted.
    const outer = @sizeOf(zerde.SortedMap(zerde.SortedMap(DepthLeaf)).Entry) + @alignOf(zerde.SortedMap(zerde.SortedMap(DepthLeaf)).Entry) - 1;
    const inner = @sizeOf(zerde.SortedMap(DepthLeaf).Entry) + @alignOf(zerde.SortedMap(DepthLeaf).Entry) - 1;
    const names = 3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1;
    try std.testing.expectEqual(outer + inner + names, comptime wire.encodeArenaSize(zerde.json, Deep, .{}, cfg));
    try std.testing.expect(peak <= outer + inner + names);
}

const EncChoice = union(enum) {
    pairs: []const EncPair,
    none,
    pub const serde = .{ .fields = .{ .pairs = .{ .max_len = 2 } } };
};

test "encode counts an array and a union as containers, and holds a union's payload and a sorted map's elements to their bounds" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..8192]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // The struct, the array and its element struct: three levels. The same levels a read counts.
    const Arrayed = struct { pair: [1]EncPair };
    const arrayed: wire.Wire(Arrayed) = .{ .pair = .{.{ .a = 1, .b = 2 }} };
    try wire.encode(zerde.json, Arrayed, &spare, mem, arrayed, &out.writer, .{}, .{}, .{ .max_depth = 3 });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Arrayed, &spare, mem, arrayed, &out.writer, .{}, .{}, .{ .max_depth = 2 }));
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(Arrayed, allocator, "{\"pair\":[{\"a\":1,\"b\":2}]}", .{}, .{ .max_depth = 2 }));
    // The struct, the union's one-entry map and its payload: three levels.
    const Chosen = struct { choice: EncChoice };
    const pairs = try build.allocator().dupe(wire.Wire(EncPair), &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 }, .{ .a = 5, .b = 6 } });
    const span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(pairs));
    var chosen: wire.Wire(Chosen) = std.mem.zeroes(wire.Wire(Chosen));
    chosen.choice.tag = 0;
    chosen.choice.payload.pairs = .{ .offset = span.offset, .len = 2 };
    try wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .max_depth = 4 });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .max_depth = 3 }));
    // The payload is a list of its variant's bound.
    chosen.choice.payload.pairs.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .max_depth = 4, .max_items = 10 }));
    // A sorted map's entries are held to the bound of the field that holds the map, and its values to the `elem` bound.
    const Nested = struct {
        m: zerde.SortedMap(zerde.SortedMap(u8)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2, .elem = .{ .max_len = 2 } } } };
    };
    const SmallEntry = zerde.SortedMap(u8).Entry;
    const LargeEntry = zerde.SortedMap(zerde.SortedMap(u8)).Entry;
    const keys = try build.allocator().dupe(u8, "abc");
    const small_entries = try build.allocator().alloc(wire.Wire(SmallEntry), 3);
    for (small_entries, 0..) |*entry, index| entry.* = .{ .key = try wire.spanOf(region.base(), keys[index..][0..1]), .value = 1 };
    const small_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(small_entries));
    const large_entries = try build.allocator().alloc(wire.Wire(LargeEntry), 3);
    for (large_entries, 0..) |*entry, index| entry.* = .{ .key = try wire.spanOf(region.base(), keys[index..][0..1]), .value = .{ .entries = .{ .offset = small_span.offset, .len = 1 } } };
    const large_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(large_entries));
    const limits = .{ .max_depth = 8, .max_items = 100 };
    var maps: wire.Wire(Nested) = .{ .m = .{ .entries = .{ .offset = large_span.offset, .len = 2 } } };
    try wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits);
    maps.m.entries.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits));
    maps.m.entries.len = 2;
    for (large_entries) |*entry| entry.value.entries.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits));
}

// ---- a Raw validator under a wire read ------------------------------------------------------------------------

/// A validator that allocates `100` bytes and gives them back.
fn hungry(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    _ = bytes;
    const block = try gpa.alloc(u8, 100);
    gpa.free(block);
}

fn RawItems(comptime Raw: type, comptime item: anytype) type {
    return struct {
        items: []const Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .items = .{ .max_len = 3, .elem = item } } };
    };
}

const cbor_pull_bytes = zerde.cbor.pullReaderScratch(.{}, 64);
const json_pull_bytes = zerde.json.pullReaderScratch(.{}, 64);
const ProfiledRaws = RawItems(zerde.cbor.Raw, .{ .max_len = 64, .validate = checkMetaCbor, .validate_bytes = cbor_pull_bytes });
const ValidatedRaws = RawItems(zerde.cbor.Raw, .{ .max_len = 64, .validate = zerde.cbor.validate, .validate_bytes = zerde.cbor.validateScratch(64) });
const PlainRaws = RawItems(zerde.cbor.Raw, .{ .max_len = 64 });
const ProfiledJsonRaws = RawItems(zerde.json.Raw, .{ .max_len = 64, .validate = checkMetaJson, .validate_bytes = json_pull_bytes });
const PlainJsonRaws = RawItems(zerde.json.Raw, .{ .max_len = 64 });

/// A CBOR map of `count` pairs of a one-byte text key and a small integer, in key order.
fn cborPairs(out: *std.ArrayList(u8), count: u8, comptime chunked: bool) !void {
    try out.append(allocator, 0xa0 + count);
    for (0..count) |index| {
        if (chunked) try out.appendSlice(allocator, &.{ 0x7f, 0x61, 'a' + @as(u8, @intCast(index)), 0xff }) else try out.appendSlice(allocator, &.{ 0x61, 'a' + @as(u8, @intCast(index)) });
        try out.append(allocator, 0x00);
    }
}

/// `{"items": [<each item>]}` as lenient CBOR.
fn cborItems(items: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x80 + @as(u8, @intCast(items.len)) });
    for (items) |item| try out.appendSlice(allocator, item);
    return out.toOwnedSlice(allocator);
}

/// The least `scratch` in which `decodeInto` of `input` (at the start of `region`) succeeds; every smaller one is `OutOfMemory`.
fn leastScratch(comptime Format: type, comptime T: type, comptime read: anytype, region: *Region, input_len: usize, output: []u8, scratch: []u8) !usize {
    var low: usize = 0;
    var high: usize = scratch.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (wire.decodeInto(Format, T, output, scratch[0..middle], region.base(), region.bytes[0..input_len], .{}, read)) |_| {
            high = middle;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            low = middle + 1;
        }
    }
    return low;
}

/// The least `output` in which `decodeInto` of `input` succeeds, which is what the read takes of it at its peak.
fn leastOutput(comptime Format: type, comptime T: type, comptime read: anytype, region: *Region, input_len: usize, output: []u8, scratch: []u8) !usize {
    var low: usize = 0;
    var high: usize = output.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (wire.decodeInto(Format, T, output[0..middle], scratch, region.base(), region.bytes[0..input_len], .{}, read)) |_| {
            high = middle;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            low = middle + 1;
        }
    }
    return low;
}

/// `input` decodes into `T` in the regions of `regionSizes`, uses of `output` what the same type without a validator uses, and takes of
/// `scratch` no more than `regionSizes` gives and one byte more than a region one byte smaller fails with.
fn expectValidatedScratch(comptime Format: type, comptime T: type, comptime Plain: type, comptime read: anytype, input: []const u8) !void {
    const sizes = comptime wire.regionSizes(Format, T, .{}, read);
    const plain_sizes = comptime wire.regionSizes(Format, Plain, .{}, read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    const output = region.bytes[std.mem.alignForward(usize, input.len, 16)..][0..sizes.output];
    var scratch: [32768]u8 = undefined;
    const decoded = try wire.decodeInto(Format, T, output, scratch[0..sizes.scratch], region.base(), region.bytes[0..input.len], .{}, read);
    // The validator took nothing of the output: what the output holds is what it holds without one.
    const plain = try wire.decodeInto(Format, Plain, output, scratch[0..plain_sizes.scratch], region.base(), region.bytes[0..input.len], .{}, read);
    try std.testing.expectEqual(plain.used, decoded.used);
    try std.testing.expect(decoded.used <= sizes.output);
    // The scratch is at least what the decode takes of it, and no smaller region will do.
    const peak = try leastScratch(Format, T, read, &region, input.len, output, &scratch);
    try std.testing.expect(peak <= sizes.scratch);
    try std.testing.expect(peak > 0);
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, T, output, scratch[0 .. peak - 1], region.base(), region.bytes[0..input.len], .{}, read));
    // And the output needs none of it, not even for the length of a call: the least output that will do is the plain type's.
    try std.testing.expectEqual(
        try leastOutput(Format, Plain, read, &region, input.len, output, scratch[0..plain_sizes.scratch]),
        try leastOutput(Format, T, read, &region, input.len, output, scratch[0..sizes.scratch]),
    );
}

test "a validator under decodeInto runs in the scratch region that regionSizes reserves, and the output is as it is without one" {
    const read = .{ .max_string_len = 64, .max_items = 200 };
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try cborPairs(&many, 20, false);
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try cborPairs(&chunked, 12, true);
    var long_text: std.ArrayList(u8) = .empty;
    defer long_text.deinit(allocator);
    try long_text.appendSlice(allocator, &.{ 0xa1, 0x61, 'k', 0x7f });
    for (0..14) |_| try long_text.appendSlice(allocator, &.{ 0x63, 'a', 'b', 'c' });
    try long_text.append(allocator, 0xff);
    const profiled = try cborItems(&.{ many.items, chunked.items, long_text.items });
    defer allocator.free(profiled);
    // The validator of `docs/schema.md`, which reads the item with a pull reader (an object of some 8 KB), and `cbor.validate`.
    try expectValidatedScratch(zerde.cbor, ProfiledRaws, PlainRaws, read, profiled);
    try expectValidatedScratch(zerde.cbor, ValidatedRaws, PlainRaws, read, profiled);
    // Nested maps and a composite key, which `cbor.validate` takes and the pull reader would not.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(allocator);
    for (0..20) |_| try nested.appendSlice(allocator, &.{ 0xa1, 0x61, 'x' });
    try nested.append(allocator, 0x00);
    var composite: std.ArrayList(u8) = .empty;
    defer composite.deinit(allocator);
    try composite.append(allocator, 0xa0 + 15);
    for (0..15) |index| try composite.appendSlice(allocator, &.{ 0x82, 0x01, @as(u8, @intCast(index)), 0x00 });
    const adversarial = try cborItems(&.{ nested.items, composite.items, many.items });
    defer allocator.free(adversarial);
    try expectValidatedScratch(zerde.cbor, ValidatedRaws, PlainRaws, read, adversarial);
}

test "a validator under a JSON decodeInto, and the strings a json.Raw decodes, take the scratch region and nothing of the output" {
    const read = .{ .max_string_len = 64, .max_items = 200 };
    // Names that need an escape, as many as the 64 bytes hold, in a profile the validator of `docs/schema.md` accepts.
    const names = "{\"\\n\":1,\"\\t\":2,\"\\r\":3,\"\\b\":4,\"\\f\":5,\"\\\"\":6,\"\\\\\":7,\"\\/\":8,\"a\":9}";
    try std.testing.expect(names.len <= 64);
    const escaped_array = comptime blk: {
        var text: [64]u8 = undefined;
        text[0] = '"';
        for (0..30) |index| {
            text[1 + 2 * index] = '\\';
            text[2 + 2 * index] = 'n';
        }
        text[61] = 'x';
        text[62] = 'x';
        text[63] = '"';
        break :blk text;
    };
    const escaped_string: []const u8 = &escaped_array;
    const unicode_names = "{\"\\u0061\":\"\\n\",\"\\u0062\":\"\\n\",\"\\u0063\":\"\\n\",\"\\u0064\":\"\\n\"}";
    try std.testing.expect(unicode_names.len <= 64);
    const input = "{\"items\":[" ++ names ++ "," ++ unicode_names ++ "]}";
    try expectValidatedScratch(zerde.json, ProfiledJsonRaws, PlainJsonRaws, read, input);
    // A Raw item with no validator: one escaped string as long as its bound, and one object whose escaped names fill it.
    try expectValidatedScratch(zerde.json, PlainJsonRaws, PlainJsonRaws, read, "{\"items\":[" ++ escaped_string ++ "]}");
    try expectValidatedScratch(zerde.json, PlainJsonRaws, PlainJsonRaws, read, "{\"items\":[" ++ names ++ "]}");
}

test "a validator that allocates more than its validate_bytes fails with OutOfMemory, in every read" {
    const Hungry = struct {
        fn Of(comptime Raw: type, comptime bytes: usize) type {
            return RawItems(Raw, .{ .max_len = 64, .validate = hungry, .validate_bytes = bytes });
        }
    };
    const cbor_input = try cborItems(&.{&.{ 0xa1, 0x61, 'a', 0x00 }});
    defer allocator.free(cbor_input);
    const json_input = "{\"items\":[{\"a\":0}]}";
    const read = .{ .max_string_len = 64, .max_items = 20 };
    // The typed read takes the block from its allocator and gives it back: the testing allocator checks it.
    inline for (.{ .{ zerde.cbor, cbor_input }, .{ zerde.json, json_input } }) |case| {
        const Format = case[0];
        const Raw = if (Format == zerde.cbor) zerde.cbor.Raw else zerde.json.Raw;
        const short = Hungry.Of(Raw, 99);
        const enough = Hungry.Of(Raw, 100);
        try std.testing.expectError(error.OutOfMemory, Format.parseSlice(short, allocator, case[1]));
        zerde.free(allocator, try Format.parseSlice(enough, allocator, case[1]));
        // The wire read runs it in the scratch region that the size reserves, and never writes past it.
        var region: Region = .{};
        @memcpy(region.bytes[0..case[1].len], case[1]);
        const input = region.bytes[0..case[1].len];
        const output = region.bytes[std.mem.alignForward(usize, input.len, 16)..];
        var scratch: [16384]u8 = undefined;
        const enough_sizes = comptime wire.regionSizes(Format, enough, .{}, read);
        const short_sizes = comptime wire.regionSizes(Format, short, .{}, read);
        try std.testing.expectEqual(short_sizes.scratch + 1, enough_sizes.scratch);
        _ = try wire.decodeInto(Format, enough, output[0..enough_sizes.output], scratch[0..enough_sizes.scratch], region.base(), input, .{}, read);
        try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, short, output[0..short_sizes.output], scratch[0..short_sizes.scratch], region.base(), input, .{}, read));
        // And `decode`, whose one arena is the sum of the two regions.
        const enough_total = comptime wire.maxArenaSize(Format, enough, .{}, read);
        const short_total = comptime wire.maxArenaSize(Format, short, .{}, read);
        var enough_arena = std.heap.FixedBufferAllocator.init(output[0..enough_total]);
        _ = try wire.decode(Format, enough, &enough_arena, region.base(), input, .{}, read);
        var short_arena = std.heap.FixedBufferAllocator.init(output[0..short_total]);
        try std.testing.expectError(error.OutOfMemory, wire.decode(Format, short, &short_arena, region.base(), input, .{}, read));
    }
}

test "a validator under a resumable read takes its block from the end of the output, and the output size counts it" {
    const strict_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 100 };
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try cborPairs(&many, 20, false);
    const input = try cborItems(&.{many.items});
    defer allocator.free(input);
    inline for (.{ .{ ProfiledRaws, cbor_pull_bytes }, .{ ValidatedRaws, zerde.cbor.validateScratch(64) } }) |case| {
        const T = case[0];
        const sizes = comptime wire.resumableRegionSizes(T, .{}, strict_read);
        const plain = comptime wire.resumableRegionSizes(PlainRaws, .{}, strict_read);
        try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
        var region: Region = .{};
        // The least output in which the whole decode succeeds, and one byte less is refused.
        var low: usize = 0;
        var high: usize = sizes.output;
        while (low < high) {
            const middle = (low + high) / 2;
            var decoder: wire.Resumable(T, .{}, strict_read) = undefined;
            decoder.init(region.bytes[0..middle], region.base());
            if (decoder.feed(input)) |_| {
                high = middle;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                low = middle + 1;
            }
        }
        // What it takes is the Raw copies and the array, and the validator's block on top of them for the length of one call.
        var decoder: wire.Resumable(T, .{}, strict_read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input);
        const used = (try decoder.finish()).used;
        // The block is exactly what the field states, and the size counts exactly that more than a read without a validator.
        try std.testing.expectEqual(used + case[1], low);
        try std.testing.expectEqual(plain.output + case[1], sizes.output);
        // The block is given back: the output holds what a read without a validator holds.
        var bare: wire.Resumable(PlainRaws, .{}, strict_read) = undefined;
        bare.init(region.bytes[0..plain.output], region.base());
        _ = try bare.feed(input);
        try std.testing.expectEqual((try bare.finish()).used, used);
    }
}

test "a validator that allocates more than its validate_bytes fails with OutOfMemory in a resumable read" {
    const strict_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 100 };
    const input = try cborItems(&.{&.{ 0xa1, 0x61, 'a', 0x00 }});
    defer allocator.free(input);
    var region: Region = .{};
    inline for (.{ 99, 100 }) |bytes| {
        const T = RawItems(zerde.cbor.Raw, .{ .max_len = 64, .validate = hungry, .validate_bytes = bytes });
        const sizes = comptime wire.resumableRegionSizes(T, .{}, strict_read);
        var decoder: wire.Resumable(T, .{}, strict_read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        if (bytes == 100) {
            _ = try decoder.feed(input);
        } else {
            try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
        }
    }
    // The same where a text stays in the stream.
    inline for (.{ 99, 100 }) |bytes| {
        const T = RawItems(zerde.cbor.Raw, .{ .max_len = 64, .validate = hungry, .validate_bytes = bytes });
        const sizes = comptime wire.streamRegionSizes(T, .{}, strict_read);
        var decoder: wire.StreamResumable(T, .{}, strict_read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        if (bytes == 100) {
            _ = try decoder.feed(input);
        } else {
            try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
        }
    }
}

test "the scratch a validator needs is the growth rule of the arena bounds, and the largest of the validators is counted" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    // `growth(n / 2 + 8, 24, 8)` for the key records and `growth(n * levels, 1, 1)` for the canonical bytes of composite keys, the most of
    // the two; the bytes win once an item can nest: 4 levels of 8 bytes do not, 65 levels of 256 do.
    try std.testing.expectEqual(@as(usize, 813), zerde.cbor.validateScratch(8));
    try std.testing.expectEqual(@as(usize, 4908), zerde.cbor.validateScratch(64));
    try std.testing.expectEqual(@as(usize, 80086), zerde.cbor.validateScratch(256));
    // A pull reader's own object is the same for every item, and a strict reader keeps nothing else.
    const object = zerde.cbor.pullReaderScratch(.{}, 64) - zerde.cbor.validateScratch(64) - 64;
    try std.testing.expect(object > 4096);
    try std.testing.expectEqual(object, zerde.cbor.pullReaderScratch(.{}, 256) - zerde.cbor.validateScratch(256) - 256);
    try std.testing.expectEqual(object, zerde.cbor.pullReaderScratch(.{ .mode = zerde.cbor.Mode.strict }, 256));
    // A shallower reader keeps fewer levels of a composite key.
    try std.testing.expect(zerde.cbor.pullReaderScratch(.{ .max_depth = 4 }, 256) < zerde.cbor.pullReaderScratch(.{}, 256));
    // JSON: the names it records (a member takes four bytes) and the strings it decodes, together at most the item.
    try std.testing.expectEqual(@as(usize, 1700), zerde.json.itemScratch(64));
    try std.testing.expectEqual(@as(usize, 6202), zerde.json.itemScratch(256));
    const json_object = zerde.json.pullReaderScratch(.{}, 64) - zerde.json.itemScratch(64);
    try std.testing.expect(json_object > 1024);
    try std.testing.expectEqual(json_object, zerde.json.pullReaderScratch(.{}, 256) - zerde.json.itemScratch(256));
    // The sizes count the largest validator of the type, whichever field or variant it is in.
    const A = struct {
        small: zerde.cbor.Raw,
        large: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{
            .small = .{ .max_len = 8, .validate = hungry, .validate_bytes = 10 },
            .large = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 },
        } };
    };
    const B = struct {
        large: zerde.cbor.Raw,
        small: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{
            .small = .{ .max_len = 8, .validate = hungry, .validate_bytes = 10 },
            .large = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 },
        } };
    };
    const Choice = union(enum) {
        small: zerde.cbor.Raw,
        large: zerde.cbor.Raw,
        pub const serde = .{ .fields = .{
            .small = .{ .max_len = 8, .validate = hungry, .validate_bytes = 10 },
            .large = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 },
        } };
    };
    const Flipped = union(enum) {
        large: zerde.cbor.Raw,
        small: zerde.cbor.Raw,
        pub const serde = Choice.serde;
    };
    const Lone = struct {
        large: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .large = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 } } };
    };
    const read = .{ .max_string_len = 8, .max_items = 20 };
    const lone = comptime wire.regionSizes(zerde.cbor, Lone, .{}, read);
    inline for (.{ A, B, Choice, Flipped }) |T| {
        try std.testing.expectEqual(lone.scratch, comptime wire.regionSizes(zerde.cbor, T, .{}, read).scratch);
    }
    // A validator that states 0 takes nothing, so a wire read of it needs no more than one without.
    const Nothing = struct {
        item: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .item = .{ .max_len = 8, .validate = zerde.cbor.validate, .validate_bytes = 0 } } };
    };
    const Bare = struct {
        item: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .item = .{ .max_len = 8 } } };
    };
    try std.testing.expectEqual(comptime wire.regionSizes(zerde.cbor, Bare, .{}, read), comptime wire.regionSizes(zerde.cbor, Nothing, .{}, read));
}

// ---- a packed struct whose backing integer is inferred ----------------------------------------------------------

const PackedInferred = packed struct { a: u4 = 0, b: u4 = 0 };
const PackedInferredPadded = packed struct { flag: bool = false, _: u3 = 0, mode: Access = .none, rest: u2 = 0 };

test "a packed struct with an inferred backing integer round trips and is refused as one with a declared one" {
    try std.testing.expect(wire.Wire(PackedInferred) == u8);
    try expectPackedRoundTrips(PackedInferred, .{ .a = 5, .b = 9 }, .{ .b = 15 });
    try expectPackedRoundTrips(PackedInferredPadded, .{ .flag = true, .mode = .write, .rest = 3 }, .{});
    const Doc = struct { p: PackedInferredPadded };
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Doc, allocator, "{\"p\":2}"));
    try std.testing.expectError(error.InvalidValue, zerde.json.parseSlice(Doc, allocator, "{\"p\":48}"));
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var region: Region = .{};
    const memory = region.memory();
    const good: PackedInferred = .{ .a = 1, .b = 2 };
    const as_wire = try wire.toWire(PackedInferred, arena_state.allocator(), region.base(), good);
    try std.testing.expectEqual(@as(u8, 0x21), as_wire);
    try std.testing.expectEqual(good, try wire.fromWire(PackedInferred, null, arena_state.allocator(), memory, as_wire));
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedInferredPadded, null, arena_state.allocator(), memory, 2));
    try std.testing.expectError(error.InvalidValue, wire.fromWire(PackedInferredPadded, null, arena_state.allocator(), memory, 0x30));
}

test "a checked struct that holds a text is no fault in a stream read where max_depth does not reach it" {
    const Checked = struct {
        name: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 } } };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const Middle = struct {
        held: Checked,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Root = struct {
        middle: Middle,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The root, the middle and the checked struct are three levels; a read at two never gets to it.
    const Stream = wire.StreamResumable(Root, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 8, .max_depth = 2 });
    try std.testing.expect(@sizeOf(Stream) > 0);
}

test "the stream check walk stops at max_depth in a type that recurses" {
    const Tree = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const Stream = wire.StreamResumable(Tree, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 8, .max_depth = 4 });
    try std.testing.expect(@sizeOf(Stream) > 0);
}

// ---- a list that draws on the shared budget holds lists of a larger element --------------------------------------

const BudgetBig = struct {
    x: [512]u8,
    id: u64 = 0,
    pub const serde = .{ .deny_unknown_fields = true };
};
const BudgetSmall = struct {
    big: []const BudgetBig,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
};
const BudgetTop = struct {
    rows: []const BudgetSmall,
    pub const serde = .{ .deny_unknown_fields = true };
};

fn budgetRows(arena: std.mem.Allocator, count: usize) ![]BudgetSmall {
    const rows = try arena.alloc(BudgetSmall, count);
    for (rows) |*row| {
        const big = try arena.alloc(BudgetBig, 1);
        big[0] = .{ .x = @splat('a'), .id = 5 };
        row.* = .{ .big = big };
    }
    return rows;
}

test "the lists below a list with no bound of its own are charged at their own element size, for encode" {
    // Two rows of one 512-byte element each, in a budget of 8 items.
    const read = .{ .max_string_len = 8, .max_items = 8 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value: BudgetTop = .{ .rows = try budgetRows(arena_state.allocator(), 2) };
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..8192]);
    const w = try wire.toWire(BudgetTop, build.allocator(), region.base(), value);
    // encode: the rebuild takes the array of two rows and the two arrays of 512 bytes.
    const bound = comptime wire.encodeArenaSize(zerde.json, BudgetTop, .{}, read);
    const peak = try rebuildPeak(BudgetTop, zerde.json, read, region.memory(), w);
    try std.testing.expect(peak >= 2 * 520);
    try std.testing.expect(peak <= bound);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[8192..][0..bound]);
    try wire.encode(zerde.json, BudgetTop, &spare, region.memory(), w, &out.writer, .{}, .{}, read);
}

test "the lists below a list with no bound of its own are charged at their own element size, for decode" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value: BudgetTop = .{ .rows = try budgetRows(arena_state.allocator(), 2) };
    var region: Region = .{};
    // decode: the value as JSON, in a region of regionSizes. A read also counts the keys and the arrays, so its budget is larger.
    const read_all = .{ .max_string_len = 600, .max_items = 24 };
    const sizes = comptime wire.regionSizes(zerde.json, BudgetTop, .{}, read_all);
    try std.testing.expect(sizes.output >= 2 * 520);
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    try zerde.serializeWith(zerde.json, &input.writer, value, .{}, .{});
    @memcpy(region.bytes[0..input.written().len], input.written());
    const output = region.bytes[std.mem.alignForward(usize, input.written().len, 16)..][0..sizes.output];
    var scratch: [64]u8 = undefined;
    const decoded = try wire.decodeInto(zerde.json, BudgetTop, output, scratch[0..sizes.scratch], region.base(), region.bytes[0..input.written().len], .{}, read_all);
    try std.testing.expect(decoded.used <= sizes.output);
    try std.testing.expect(decoded.used >= 2 * 520);
}

test "a validator below a list with no bound of its own is counted in the scratch" {
    const Holder = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 } } };
    };
    const Top = struct {
        rows: []const Holder,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const lone = comptime wire.regionSizes(zerde.cbor, struct {
        raw: zerde.cbor.Raw,
        pub const serde = Holder.serde;
    }, .{}, .{ .max_string_len = 8, .max_items = 20 });
    try std.testing.expectEqual(lone.scratch, (comptime wire.regionSizes(zerde.cbor, Top, .{}, .{ .max_string_len = 8, .max_items = 20 })).scratch);
}

test "the shared budget of a list is charged at the size and alignment of the largest list below it" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    // Each budget item is at most one 520-byte element plus its 8-byte alignment, not the 8-byte row that holds the list.
    inline for (.{ 4, 16, 100 }) |n| {
        try std.testing.expectEqual(@as(usize, (520 + 8) * n), comptime wire.encodeArenaSize(zerde.json, BudgetTop, .{}, .{ .max_items = n }));
        // And a decode, whose lists are charged the same, with the slack of the output on top.
        try std.testing.expectEqual(@as(usize, 528 * n + 256), (comptime wire.regionSizes(zerde.cbor, BudgetTop, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 600, .max_items = n })).output);
    }
}

test "toWire writes the presence byte 1 and the index of the variant as its tag" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..1024]);
    const some = try wire.toWire(?u32, build.allocator(), region.base(), 7);
    try std.testing.expectEqual(@as(u8, 1), some.present);
    try std.testing.expectEqual(@as(u32, 7), some.value);
    try std.testing.expectEqual(@as(u8, 0), (try wire.toWire(?u32, build.allocator(), region.base(), null)).present);
    const Choice = union(enum) { a: u8, b: u16, c: u32, d };
    const c = try wire.toWire(Choice, build.allocator(), region.base(), .{ .c = 9 });
    try std.testing.expectEqual(@as(u8, 2), c.tag);
    try std.testing.expectEqual(@as(u32, 9), c.payload.c);
    try std.testing.expectEqual(@as(u8, 3), (try wire.toWire(Choice, build.allocator(), region.base(), .d)).tag);
}

test "lists that share the budget are charged by the most, not the sum, of what one item of it can cost" {
    const Big = struct {
        x: [512]u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The large bounded list makes the cap generous, so the shared lists are charged by their own figure.
    const One = struct {
        a: []const u16,
        big: []const Big,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
    };
    const Two = struct {
        a: []const u16,
        b: []const u16,
        big: []const Big,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 100 };
    try std.testing.expectEqual(comptime wire.regionSizes(zerde.cbor, One, .{}, read), comptime wire.regionSizes(zerde.cbor, Two, .{}, read));
}

// Diagnostics

/// Parses `input` with diagnostics, expects `expected_err`, and compares the formatted diagnostic with `expected_text`.
fn expectDiagnostic(comptime Format: type, comptime T: type, input: []const u8, comptime serde_cfg: anytype, comptime format_cfg: anytype, expected_err: anyerror, expected_text: []const u8) !zerde.Diagnostic {
    var d: zerde.Diagnostic = .{};
    const err = if (zerde.parseSliceWithDiagnostics(Format, T, allocator, input, &d, serde_cfg, format_cfg)) |_| return error.TestUnexpectedSuccess else |err| err;
    try std.testing.expectEqual(expected_err, err);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try d.format(&out.writer, err);
    try std.testing.expectEqualStrings(expected_text, out.written());
    return d;
}

const DenyA = struct {
    a: u32,
    pub const serde = .{ .deny_unknown_fields = true };
};

fn NestedList(comptime n: usize) type {
    return if (n == 0) u32 else []const NestedList(n - 1);
}

test "a JSON diagnostic names an integer field given a float" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":1.5}", .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 5, line 1, column 6): expected integer, found float");
}

test "a JSON diagnostic points at the failing value's first byte, past whitespace" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\n  \"a\": true\n}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 9, line 2, column 8): expected integer, found bool");
}

test "a JSON diagnostic names a missing field of a nested struct" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32, b: struct { c: u32, d: u32 } }, "{\"a\":1,\"b\":{\"c\":2}}", .{}, .{}, error.MissingField, "MissingField at root.b (offset 18, line 1, column 19): missing field \"d\"");
}

test "a JSON diagnostic names an unknown field's key" {
    _ = try expectDiagnostic(zerde.json, DenyA, "{\"a\":1,\"zz\":2}", .{}, .{}, error.UnknownField, "UnknownField (offset 12, line 1, column 13): unknown field \"zz\"");
}

test "a JSON diagnostic names a duplicate field" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":1,\"a\":2}", .{}, .{}, error.DuplicateField, "DuplicateField (offset 11, line 1, column 12): duplicate field \"a\"");
}

test "a JSON diagnostic names a field that refuses null" {
    _ = try expectDiagnostic(zerde.json, struct { x: ?u32 }, "{\"x\":null}", .{ .fields = .{ .x = .{ .optional = .absent } } }, .{}, error.UnexpectedType, "UnexpectedType at root.x (offset 5, line 1, column 6): expected integer, found null");
}

test "a JSON diagnostic gives an element's own length bound" {
    _ = try expectDiagnostic(zerde.json, struct { xs: []const []const u8 }, "{\"xs\":[\"abc\"]}", .{ .fields = .{ .xs = .{ .max_len = 10, .elem = .{ .max_len = 2 } } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.xs[0] (offset 7, line 1, column 8): length must be at most 2");
}

test "a JSON diagnostic gives a field's maximum length" {
    _ = try expectDiagnostic(zerde.json, struct { name: []const u8 }, "{\"name\":\"abcd\"}", .{ .fields = .{ .name = .{ .max_len = 3 } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.name (offset 8, line 1, column 9): length must be at most 3");
}

test "a JSON diagnostic gives an integer type's range on overflow" {
    _ = try expectDiagnostic(zerde.json, struct { n: u8 }, "{\"n\":300}", .{}, .{}, error.IntegerOverflow, "IntegerOverflow at root.n (offset 5, line 1, column 6): value must be within [0, 255]");
}

test "a JSON diagnostic gives a field's maximum value" {
    _ = try expectDiagnostic(zerde.json, struct { n: u32 }, "{\"n\":20}", .{ .fields = .{ .n = .{ .max = 10 } } }, .{}, error.ValueOutOfRange, "ValueOutOfRange at root.n (offset 5, line 1, column 6): value must be at most 10");
}

test "a JSON syntax error is not reported as a kind mismatch" {
    const d = try expectDiagnostic(zerde.json, []const u32, "[1 2]", .{}, .{}, error.UnexpectedToken, "UnexpectedToken (offset 4, line 1, column 5)");
    try std.testing.expect(d.detail == .none);
}

/// `text` `n` times over, at compile time.
fn times(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    comptime var out: [text.len * n]u8 = undefined;
    inline for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    const final = out;
    return &final;
}

test "a JSON diagnostic keeps the innermost 64 path segments" {
    @setEvalBranchQuota(100_000);
    const input = times("[", 70) ++ "\"x\"" ++ times("]", 70);
    _ = try expectDiagnostic(zerde.json, NestedList(70), input, .{}, .{}, error.InvalidNumber, "InvalidNumber at root[...]" ++ times("[0]", 64) ++ " (offset 70, line 1, column 71): expected integer, found string");
}

test "a JSON diagnostic keeps the first 64 bytes of a long unknown key" {
    _ = try expectDiagnostic(zerde.json, DenyA, "{\"" ++ times("k", 70) ++ "\":1}", .{}, .{}, error.UnknownField, "UnknownField (offset 74, line 1, column 75): unknown field \"" ++ times("k", 64) ++ "...\"");
}

test "a JSON diagnostic gives a field's minimum length" {
    _ = try expectDiagnostic(zerde.json, struct { name: []const u8 }, "{\"name\":\"a\"}", .{ .fields = .{ .name = .{ .min_len = 2 } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.name (offset 8, line 1, column 9): length must be at least 2");
}

test "a JSON diagnostic gives a field's value range" {
    _ = try expectDiagnostic(zerde.json, struct { n: u32 }, "{\"n\":20}", .{ .fields = .{ .n = .{ .min = 1, .max = 10 } } }, .{}, error.ValueOutOfRange, "ValueOutOfRange at root.n (offset 5, line 1, column 6): value must be within [1, 10]");
}

test "a malformed JSON token has no kind" {
    const d = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":nope}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 5, line 1, column 6)");
    try std.testing.expect(d.detail == .none);
}

test "a JSON diagnostic names a union variant's payload" {
    _ = try expectDiagnostic(zerde.json, union(enum) { a: u32 }, "{\"a\":\"x\"}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 5, line 1, column 6): expected integer, found string");
}

test "a CBOR diagnostic names an integer field given text" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0x61, 0x78 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found string");
}

test "a CBOR diagnostic names an array element" {
    _ = try expectDiagnostic(zerde.cbor, struct { xs: []const bool }, &.{ 0xa1, 0x62, 0x78, 0x73, 0x82, 0xf5, 0x01 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.xs[1] (offset 6): expected bool, found integer");
}

test "a CBOR diagnostic expects bytes for a byte array" {
    _ = try expectDiagnostic(zerde.cbor, struct { d: [4]u8 }, &.{ 0xa1, 0x61, 0x64, 0x64, 0x61, 0x62, 0x63, 0x64 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.d (offset 3): expected bytes, found string");
}

test "a CBOR diagnostic reads through the self-described tag" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xd9, 0xd9, 0xf7, 0x61, 0x78 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found string");
}

test "a CBOR diagnostic names a float" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xf9, 0x3e, 0x00 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found float");
}

test "a CBOR diagnostic names a tag" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xc1, 0x00 }, .{}, .{}, error.UnexpectedTag, "UnexpectedTag at root.a (offset 3): expected integer, found tag");
}

test "a CBOR unknown key that is not text has no text" {
    _ = try expectDiagnostic(zerde.cbor, DenyA, &.{ 0xa1, 0x01, 0x00 }, .{}, .{}, error.UnknownField, "UnknownField (offset 2): unknown field");
}

const strict_cbor = .{ .mode = zerde.cbor.Mode.strict };
const merge_serde = .{ .declared_in_order = true, .deny_unknown_fields = true };

test "a strict CBOR merge walk names a missing field" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32, b: u32 }, &.{ 0xa1, 0x61, 0x61, 0x01 }, merge_serde, strict_cbor, error.MissingField, "MissingField (offset 4): missing field \"b\"");
}

test "a strict CBOR merge walk names an unknown field" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32, b: u32 }, &.{ 0xa2, 0x61, 0x61, 0x01, 0x61, 0x63, 0x02 }, merge_serde, strict_cbor, error.UnknownField, "UnknownField (offset 6): unknown field \"c\"");
}

test "a strict CBOR diagnostic names the self-described tag it refuses" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xd9, 0xd9, 0xf7, 0x61, 0x78 }, .{}, strict_cbor, error.UnexpectedTag, "UnexpectedTag at root.a (offset 3): expected integer, found tag");
}

test "a strict CBOR tag on a nested key is not the value's own" {
    const d = try expectDiagnostic(zerde.cbor, struct { a: struct { b: u32 } }, &.{ 0xa1, 0x61, 0x61, 0xa1, 0xc1, 0x61, 0x62, 0x01 }, .{}, strict_cbor, error.UnexpectedTag, "UnexpectedTag at root.a (offset 5)");
    try std.testing.expect(d.detail == .none);
}
// ---- profile options: `allowed_tags`, `allowed_key_kinds`, `allowed_simple_values` --------------------------------------------

const ProfileText = struct {
    a: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};
const ProfileInt = struct {
    a: u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .key = 1 } } };
};
const ProfileUnion = union(enum) {
    a: u8,
    b: u8,
    pub const serde = .{ .fields = .{ .b = .{ .key = 2 } } };
};
const ProfileLabels = zerde.SortedMap(u8);
const ProfileBoxed = struct {
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 32 } } };
};
const ProfileScalars = struct {
    b: bool,
    n: ?u8 = null,
    pub const serde = .{ .deny_unknown_fields = true };
};
const ProfileNull = struct { n: ?u8 = null };
const ProfileBool = struct { b: bool };

const lenient_and_strict = [_]zerde.cbor.Mode{ .lenient, .strict };

/// `input` reads with `read_cfg` as a `T` when `expected` is null, and is refused with `expected` otherwise.
fn expectProfile(comptime T: type, comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const got = zerde.cbor.parseSliceWith(T, arena_state.allocator(), input, .{}, read_cfg);
    if (expected) |err| {
        try std.testing.expectError(err, got);
    } else {
        _ = try got;
    }
}

/// The same for a dynamic `zerde.Value`, which reads a map key as text.
fn expectValueProfile(comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    const got = zerde.value.parseSliceWith(zerde.cbor, allocator, input, read_cfg);
    if (expected) |err| {
        try std.testing.expectError(err, got);
    } else {
        var read = try got;
        read.deinit(allocator);
    }
}

/// The same for the pull reader: the events of the item up to its end, or the error that stops them.
fn expectPullProfile(comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    var pull = try zerde.cbor.pullReader(allocator, input, read_cfg);
    defer pull.deinit();
    var refused: ?anyerror = null;
    while (pull.next() catch |err| blk: {
        refused = err;
        break :blk null;
    }) |_| {}
    try std.testing.expectEqual(expected, refused);
}

test "allowed_tags refuses a tag outside the list wherever it is, and an empty list refuses 55799 too" {
    inline for (lenient_and_strict) |mode| {
        const none = .{ .mode = mode, .allowed_tags = &.{} };
        // A skipped value, a skipped key, a Raw item at the root of its field and inside an array.
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0x81, 0xd9, 0xd9, 0xf7, 0x00 });
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
        try expectProfile(ProfileBoxed, none, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
        try expectProfile(ProfileBoxed, none, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0xd9, 0xd9, 0xf7, 0x00 });
        // A typed field, a pull-reader event.
        try expectProfile(ProfileText, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
        try expectProfile(ProfileText, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x01 });
        try expectPullProfile(none, error.UnexpectedTag, &.{ 0xd9, 0xd9, 0xf7, 0x00 });
        try expectPullProfile(none, error.UnexpectedTag, &.{ 0x81, 0xc1, 0x00 });
        // No tag, no refusal.
        try expectProfile(Probe, none, null, &.{ 0xa1, 0x61, 'x', 0x81, 0x00 });
        try expectProfile(ProfileBoxed, none, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0x00 });
        try expectPullProfile(none, null, &.{ 0x81, 0x00 });
    }
    // The default reads 55799 and a skipped tag in lenient mode.
    try expectProfile(ProfileText, .{}, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    try expectProfile(Probe, .{}, null, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(ProfileText, .{ .allowed_tags = null }, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
}

test "allowed_tags only narrows: a listed tag is read where a tag is read without the list" {
    const one = .{ .allowed_tags = &.{1} };
    // In a skipped value, a skipped key, and a Raw item (alone and nested) tag 1 is read and tag 0 is refused.
    try expectProfile(Probe, one, null, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(Probe, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc0, 0x00 });
    try expectProfile(Probe, one, null, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, one, error.UnexpectedTag, &.{ 0xa1, 0xc0, 0x61, 'x', 0x00 });
    try expectProfile(ProfileBoxed, one, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
    try expectProfile(ProfileBoxed, one, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xc1, 0x00, 0xc1, 0x01 });
    try expectProfile(ProfileBoxed, one, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xc1, 0x00, 0xc0, 0x01 });
    // A typed field still refuses tag 1, and the list does not admit 55799 into one.
    try expectProfile(ProfileText, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x01 });
    try expectProfile(ProfileText, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    // 55799 listed: a typed field reads through it in lenient mode, as it does by default, and a skipped one is read.
    const described = .{ .allowed_tags = &.{55799} };
    try expectProfile(ProfileText, described, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    try expectProfile(Probe, described, null, &.{ 0xa1, 0x61, 'x', 0xd9, 0xd9, 0xf7, 0x00 });
    try expectProfile(Probe, described, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    // A union key and a `SortedMap` key read through 55799 only, so tag 1 is refused there though the list has it.
    try expectProfile(ProfileUnion, one, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectProfile(ProfileLabels, one, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A struct key that is no field is skipped, so there tag 1 is read; with unknown fields denied it is an unknown field.
    try expectProfile(ProfileBoxed, one, error.UnknownField, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A strict read refuses every tag whatever the list says.
    const strict_one = .{ .mode = zerde.cbor.Mode.strict, .allowed_tags = &.{ 1, 55799 } };
    try expectProfile(Probe, strict_one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(ProfileBoxed, strict_one, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
    // A tag number past 32 bits and a list held in a `ReadConfig` (a slice) are matched the same way.
    const wide: zerde.cbor.ReadConfig = .{ .allowed_tags = &[_]u64{ 0x1_0000_0000, 7 } };
    try expectProfile(Probe, wide, null, &.{ 0xa1, 0x61, 'x', 0xdb, 0, 0, 0, 1, 0, 0, 0, 0, 0x00 });
    try expectProfile(Probe, wide, null, &.{ 0xa1, 0x61, 'x', 0xc7, 0x00 });
    try expectProfile(Probe, wide, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc8, 0x00 });
    try expectProfile(Probe, wide, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xdb, 0, 0, 0, 2, 0, 0, 0, 0, 0x00 });
}

/// One key of each kind, then the value 0x0a: a map of one entry for `Probe`, which skips a key that is not its field.
const key_of_kind = [_]struct { kind: zerde.cbor.MapKeyKind, key: []const u8 }{
    .{ .kind = .unsigned, .key = &.{0x00} },
    .{ .kind = .negative, .key = &.{0x20} },
    .{ .kind = .bytes, .key = &.{ 0x41, 0x61 } },
    .{ .kind = .text, .key = &.{ 0x61, 'x' } },
    .{ .kind = .array, .key = &.{0x80} },
    .{ .kind = .map, .key = &.{0xa0} },
    .{ .kind = .simple, .key = &.{0xf4} },
    .{ .kind = .float, .key = &.{ 0xf9, 0x3c, 0x00 } },
    .{ .kind = .tagged, .key = &.{ 0xc1, 0x00 } },
};

test "allowed_key_kinds admits exactly the kinds it lists, for every kind of key" {
    inline for (lenient_and_strict) |mode| {
        inline for (comptime std.enums.values(zerde.cbor.MapKeyKind)) |listed| {
            const cfg = .{ .mode = mode, .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{listed} };
            for (key_of_kind) |case| {
                var input: std.ArrayList(u8) = .empty;
                defer input.deinit(allocator);
                try input.append(allocator, 0xa1);
                try input.appendSlice(allocator, case.key);
                try input.append(allocator, 0x0a);
                // A strict read has no tag, so a tagged key is `UnexpectedTag` there whatever the list.
                const expected: ?anyerror = if (case.kind == .tagged and mode == .strict) error.UnexpectedTag else if (case.kind == listed) null else error.UnexpectedType;
                try expectProfile(Probe, cfg, expected, input.items);
            }
        }
    }
}

const ProfileBoxedInt = struct {
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .key = 1, .max_len = 32 } } };
};

test "allowed_key_kinds refuses a key of another kind in a struct, a union, a skipped value, a Raw item and the pull reader, whatever the schema" {
    inline for (lenient_and_strict) |mode| {
        const text_only = .{ .mode = mode, .allowed_key_kinds = &.{.text} };
        // An integer key is refused even where it names a declared integer field or variant.
        try expectProfile(ProfileInt, text_only, error.UnexpectedType, &.{ 0xa1, 0x01, 0x01 });
        try expectProfile(ProfileUnion, text_only, error.UnexpectedType, &.{ 0xa1, 0x02, 0x01 });
        try expectProfile(Probe, text_only, error.UnexpectedType, &.{ 0xa1, 0x61, 'x', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0xa1, 0x20, 0x0a });
        try expectPullProfile(text_only, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
        try expectPullProfile(text_only, error.UnexpectedType, &.{ 0x81, 0xa1, 0x41, 0x61, 0x0a });
        // A text key is read in each of them.
        try expectProfile(ProfileText, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileUnion, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(Probe, text_only, null, &.{ 0xa1, 0x61, 'x', 0xa1, 0x61, 'y', 0x0a });
        try expectProfile(ProfileBoxed, text_only, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x61, 'y', 0x0a });
        try expectPullProfile(text_only, null, &.{ 0xa1, 0x61, 'a', 0x0a });

        // Integer keys only: a text key is refused in a struct, a union, a `SortedMap`, a dynamic `Value`, a skipped
        // value and a Raw item.
        const integers = .{ .mode = mode, .allowed_key_kinds = &.{ .unsigned, .negative } };
        try expectProfile(ProfileText, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileInt, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileUnion, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileLabels, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectValueProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(Probe, integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0xa1, 0x61, 'y', 0x0a });
        try expectProfile(ProfileBoxedInt, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0xa1, 0x61, 'y', 0x0a });
        try expectPullProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x0a });
        // An integer key is read in each of them.
        try expectProfile(ProfileInt, integers, null, &.{ 0xa1, 0x01, 0x01 });
        try expectProfile(ProfileUnion, integers, null, &.{ 0xa1, 0x02, 0x01 });
        try expectProfile(Probe, integers, null, &.{ 0xa1, 0x20, 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxedInt, integers, null, &.{ 0xa1, 0x01, 0xa1, 0x20, 0x0a });
        try expectPullProfile(integers, null, &.{ 0xa1, 0x00, 0x0a });
        // A `SortedMap` and a `Value` read a text key only, so an integer-only list reads neither of them.
        try expectProfile(ProfileLabels, integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0x01 });
        try expectValueProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0x01 });
        // A `SortedMap` and a `Value` read text keys under a list that has them.
        try expectProfile(ProfileLabels, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectValueProfile(text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
    }
}

test "a resumable read honours allowed_key_kinds in a struct, a union, a SortedMap and a Raw item, as the whole read does" {
    const text_only = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const integers = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .unsigned, .negative } };
    try expectRefusedInChunks(ProfileInt, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x01, 0x01 });
    try expectRefusedInChunks(ProfileUnion, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x02, 0x01 });
    try expectRefusedInChunks(ProfileBoxed, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
    try expectRefusedInChunks(ProfileBoxed, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xa1, 0x41, 0x61, 0x0a, 0x00 });
    try expectRefusedInChunks(ProfileText, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileUnion, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileBoxedInt, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0xa1, 0x61, 'y', 0x0a });
    try expectRefusedInChunks(ProfileBoxedInt, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0x82, 0xa1, 0x61, 'y', 0x0a, 0x00 });
    // What the lists admit reads as the whole read does, for the input cut at every offset.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{
        .{ ProfileText, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileUnion, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileLabels, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileBoxed, text_only, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xa1, 0x61, 'y', 0x0a, 0x00 } },
        .{ ProfileInt, integers, &[_]u8{ 0xa1, 0x01, 0x01 } },
        .{ ProfileUnion, integers, &[_]u8{ 0xa1, 0x02, 0x01 } },
        .{ ProfileBoxedInt, integers, &[_]u8{ 0xa1, 0x01, 0xa1, 0x20, 0x0a } },
    }) |case| {
        const whole = try zerde.cbor.parseSliceWith(case[0], arena, case[2], .{}, case[1]);
        for (0..case[2].len + 1) |cut| {
            const got = try readInChunks(case[0], .{}, case[1], arena, case[2], &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
}

test "tag 55799 on a key is a tag first and then a key of the kind it wraps" {
    const text_55799 = [_]u8{ 0xd9, 0xd9, 0xf7, 0x61, 'a' };
    // A profile with no tags refuses it as a tag, in every place a key is read.
    const profile = .{ .allowed_tags = &.{}, .allowed_key_kinds = &.{ .unsigned, .negative, .text }, .allowed_simple_values = &.{ .boolean, .null_value } };
    try expectProfile(Probe, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileText, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileUnion, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileBoxed, profile, error.UnexpectedTag, &(.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1 } ++ text_55799 ++ .{0x01}));
    // With tags unrestricted, the key is the text key it wraps: the kind list sees `text`.
    const text_only = .{ .allowed_key_kinds = &.{.text} };
    try expectProfile(Probe, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileUnion, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileBoxed, text_only, null, &(.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1 } ++ text_55799 ++ .{0x01}));
    const integers = .{ .allowed_key_kinds = &.{ .unsigned, .negative } };
    try expectProfile(Probe, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileUnion, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    // 55799 around an integer key is an integer key.
    try expectProfile(Probe, integers, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x00, 0x0a });
    // A key with any other tag is `tagged`, also when 55799 is inside it; `tagged` listed admits it, in a skipped key.
    const no_tagged = .{ .allowed_key_kinds = &.{ .unsigned, .negative, .text } };
    try expectProfile(Probe, no_tagged, error.UnexpectedType, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, no_tagged, error.UnexpectedType, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xc1, 0x61, 'x', 0x00 });
    const with_tagged = .{ .allowed_key_kinds = &.{ .text, .tagged } };
    try expectProfile(Probe, with_tagged, null, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, with_tagged, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xc1, 0x61, 'x', 0x00 });
    // A union or `SortedMap` key reads through 55799 only, so another tag is refused there without the list too.
    try expectProfile(ProfileUnion, with_tagged, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectProfile(ProfileLabels, with_tagged, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A strict read has no tag at all.
    try expectProfile(Probe, .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} }, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x00}));
}

/// One simple value of each kind, in the position of the value `x` of a `Probe`'s map.
const simple_of_kind = [_]struct { kind: zerde.cbor.SimpleKind, head: []const u8 }{
    .{ .kind = .boolean, .head = &.{0xf4} },
    .{ .kind = .boolean, .head = &.{0xf5} },
    .{ .kind = .null_value, .head = &.{0xf6} },
    .{ .kind = .undefined_value, .head = &.{0xf7} },
    .{ .kind = .unassigned, .head = &.{0xf0} },
    .{ .kind = .unassigned, .head = &.{ 0xf8, 0x20 } },
    .{ .kind = .unassigned, .head = &.{ 0xf8, 0xff } },
};

test "allowed_simple_values admits exactly the kinds it lists, and never refuses a float" {
    inline for (lenient_and_strict) |mode| {
        inline for (comptime std.enums.values(zerde.cbor.SimpleKind)) |listed| {
            const cfg = .{ .mode = mode, .allowed_simple_values = &[_]zerde.cbor.SimpleKind{listed} };
            for (simple_of_kind) |case| {
                const expected: ?anyerror = if (case.kind == listed) null else error.UnexpectedToken;
                // A skipped value, a Raw item, inside an array, as a map key.
                var skipped: std.ArrayList(u8) = .empty;
                defer skipped.deinit(allocator);
                try skipped.appendSlice(allocator, &.{ 0xa1, 0x61, 'x' });
                try skipped.appendSlice(allocator, case.head);
                try expectProfile(Probe, cfg, expected, skipped.items);
                var raw: std.ArrayList(u8) = .empty;
                defer raw.deinit(allocator);
                try raw.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81 });
                try raw.appendSlice(allocator, case.head);
                try expectProfile(ProfileBoxed, cfg, expected, raw.items);
                var key: std.ArrayList(u8) = .empty;
                defer key.deinit(allocator);
                try key.append(allocator, 0xa1);
                try key.appendSlice(allocator, case.head);
                try key.append(allocator, 0x0a);
                try expectProfile(Probe, cfg, expected, key.items);
                // The pull reader has an event for false, true and null only, and refuses another simple value without the list too.
                const event = case.kind == listed and (listed == .boolean or listed == .null_value);
                try expectPullProfile(cfg, if (event) null else error.UnexpectedToken, case.head);
            }
            // Floats are not simple values, as a value or as a key.
            try expectProfile(Probe, cfg, null, &.{ 0xa1, 0x61, 'x', 0xf9, 0x3c, 0x00 });
            try expectProfile(Probe, cfg, null, &.{ 0xa1, 0xf9, 0x3c, 0x00, 0x0a });
        }
        // An empty list refuses every simple value and reads no float less.
        const none = .{ .mode = mode, .allowed_simple_values = &.{} };
        try expectProfile(Probe, none, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf5 });
        try expectProfile(Probe, none, null, &.{ 0xa1, 0x61, 'x', 0xf9, 0x3e, 0x00 });
    }
}

test "allowed_simple_values refuses null and a bool in a typed field and in the pull reader and the resumable read" {
    inline for (lenient_and_strict) |mode| {
        const booleans = .{ .mode = mode, .allowed_simple_values = &.{.boolean} };
        const nulls = .{ .mode = mode, .allowed_simple_values = &.{.null_value} };
        try expectProfile(ProfileNull, booleans, error.UnexpectedToken, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileNull, booleans, null, &.{ 0xa1, 0x61, 'n', 0x01 });
        try expectProfile(ProfileNull, nulls, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileBool, nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'b', 0xf5 });
        try expectProfile(ProfileBool, nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'b', 0xf4 });
        try expectProfile(ProfileBool, booleans, null, &.{ 0xa1, 0x61, 'b', 0xf5 });
        try expectValueProfile(booleans, error.UnexpectedToken, &.{ 0xa1, 0x61, 'a', 0xf6 });
        try expectValueProfile(nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'a', 0xf5 });
        try expectValueProfile(nulls, null, &.{ 0xa1, 0x61, 'a', 0xf6 });
        try expectPullProfile(booleans, error.UnexpectedToken, &.{0xf6});
        try expectPullProfile(nulls, error.UnexpectedToken, &.{0xf5});
        try expectPullProfile(booleans, null, &.{0xf5});
        try expectPullProfile(nulls, null, &.{0xf6});
    }
    const booleans = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.boolean} };
    const nulls = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.null_value} };
    // Keys in encoded order, "b" and "n".
    try expectRefusedInChunks(ProfileScalars, .{}, booleans, error.UnexpectedToken, &.{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 });
    try expectRefusedInChunks(ProfileScalars, .{}, nulls, error.UnexpectedToken, &.{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 });
    try expectRefusedInChunks(ProfileBoxed, .{}, booleans, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xf5, 0xf7 });
    try expectRefusedInChunks(ProfileBoxed, .{}, booleans, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0xf6, 0x0a });
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const both = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{ .boolean, .null_value } };
    const input = [_]u8{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 };
    const whole = try zerde.cbor.parseSliceWith(ProfileScalars, arena_state.allocator(), &input, .{}, both);
    for (0..input.len + 1) |cut| {
        try std.testing.expectEqualDeep(whole, try readInChunks(ProfileScalars, .{}, both, arena_state.allocator(), &input, &.{cut}));
    }
}

test "a profile narrower than a stored-data profile refuses an integer key and a null where the wider one reads them" {
    // No tags, text keys, booleans only.
    inline for (lenient_and_strict) |mode| {
        const narrow = .{ .mode = mode, .allowed_tags = &.{}, .allowed_key_kinds = &.{.text}, .allowed_simple_values = &.{.boolean} };
        const wide = .{ .mode = mode, .allowed_tags = &.{}, .allowed_key_kinds = &.{ .unsigned, .negative, .text }, .allowed_simple_values = &.{ .boolean, .null_value } };
        const cases = [_]struct { input: []const u8, narrow: ?anyerror, wide: ?anyerror }{
            // A null in a skipped value, a Raw item, a nested array and a map value; an integer key in a skipped map.
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0x81, 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xa1, 0x61, 'y', 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x00, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            .{ .input = &.{ 0xa1, 0x20, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xa1, 0x01, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            // What both refuse, and what both read.
            .{ .input = &.{ 0xa1, 0x41, 0x61, 0x0a }, .narrow = error.UnexpectedType, .wide = error.UnexpectedType },
            .{ .input = &.{ 0xa1, 0xf4, 0x0a }, .narrow = error.UnexpectedType, .wide = error.UnexpectedType },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf7 }, .narrow = error.UnexpectedToken, .wide = error.UnexpectedToken },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf5 }, .narrow = null, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf9, 0x3c, 0x00 }, .narrow = null, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 }, .narrow = error.UnexpectedTag, .wide = error.UnexpectedTag },
        };
        for (cases) |case| {
            try expectProfile(Probe, narrow, case.narrow, case.input);
            try expectProfile(Probe, wide, case.wide, case.input);
        }
        // The same in a Raw item and a typed field.
        try expectProfile(ProfileBoxed, narrow, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xf6 });
        try expectProfile(ProfileBoxed, wide, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xf6 });
        try expectProfile(ProfileBoxed, narrow, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, wide, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileNull, narrow, error.UnexpectedToken, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileNull, wide, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectPullProfile(narrow, error.UnexpectedToken, &.{ 0x81, 0xf6 });
        try expectPullProfile(wide, null, &.{ 0x81, 0xf6 });
        try expectPullProfile(narrow, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
        try expectPullProfile(wide, null, &.{ 0xa1, 0x00, 0x0a });
    }
}

test "the default config reads every key kind, simple value and tag that a read accepts without the lists" {
    inline for (.{ .{}, .{ .allowed_tags = null, .allowed_key_kinds = null, .allowed_simple_values = null }, zerde.cbor.ReadConfig{} }) |cfg| {
        for (key_of_kind) |case| {
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(allocator);
            try input.append(allocator, 0xa1);
            try input.appendSlice(allocator, case.key);
            try input.append(allocator, 0x0a);
            try expectProfile(Probe, cfg, null, input.items);
        }
        for (simple_of_kind) |case| {
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(allocator);
            try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'x' });
            try input.appendSlice(allocator, case.head);
            try expectProfile(Probe, cfg, null, input.items);
        }
        try expectProfile(ProfileText, cfg, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
        try expectProfile(ProfileNull, cfg, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileBool, cfg, null, &.{ 0xa1, 0x61, 'b', 0xf5 });
    }
    // A `ReadConfig` with lists reads as an anonymous one does.
    const kinds: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{.text}, .allowed_simple_values = &[_]zerde.cbor.SimpleKind{.boolean} };
    try expectProfile(Probe, kinds, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
    try expectProfile(Probe, kinds, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf6 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x61, 'x', 0xf5 });
}

test "a read from a reader (the deserializer that owns its input) applies the three options too" {
    const text_only = .{ .allowed_tags = &.{}, .allowed_key_kinds = &.{.text}, .allowed_simple_values = &.{.boolean} };
    const cases = [_]struct { input: []const u8, expected: ?anyerror }{
        .{ .input = &.{ 0xa1, 0x00, 0x01 }, .expected = error.UnexpectedType },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xf6 }, .expected = error.UnexpectedToken },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 }, .expected = error.UnexpectedTag },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xf5 }, .expected = null },
    };
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(case.input);
        const got = zerde.cbor.deserializeWith(Probe, allocator, &reader, .{}, text_only);
        if (case.expected) |err| {
            try std.testing.expectError(err, got);
        } else {
            _ = try got;
        }
    }
}

test "a bool or null field met an item of another type is a type error, whatever allowed_simple_values lists" {
    inline for (lenient_and_strict) |mode| {
        const nulls = .{ .mode = mode, .allowed_simple_values = &.{.null_value} };
        const booleans = .{ .mode = mode, .allowed_simple_values = &.{.boolean} };
        try expectProfile(ProfileBool, nulls, error.UnexpectedType, &.{ 0xa1, 0x61, 'b', 0x01 });
        try expectProfile(ProfileNull, booleans, error.UnexpectedType, &.{ 0xa1, 0x61, 'n', 0x61, 'x' });
        try expectProfile(ProfileBool, booleans, error.UnexpectedType, &.{ 0xa1, 0x61, 'b', 0xf9, 0x3c, 0x00 });
    }
    // The resumable read agrees on a tag in a key: a strict read has none, so it is a tag and not a key of a kind.
    const text_only = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    try expectRefusedInChunks(ProfileText, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A list held in a `ReadConfig` (a slice) of several kinds admits each of them.
    const kinds: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{ .text, .unsigned, .float } };
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x00, 0x00 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0xf9, 0x3c, 0x00, 0x00 });
    try expectProfile(Probe, kinds, error.UnexpectedType, &.{ 0xa1, 0x20, 0x00 });
    const simples: zerde.cbor.ReadConfig = .{ .allowed_simple_values = &[_]zerde.cbor.SimpleKind{ .boolean, .unassigned } };
    try expectProfile(Probe, simples, null, &.{ 0xa1, 0x61, 'x', 0xf5 });
    try expectProfile(Probe, simples, null, &.{ 0xa1, 0x61, 'x', 0xf0 });
    try expectProfile(Probe, simples, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf6 });
}

test "a ReadConfig written with list literals applies its lists" {
    const profile: zerde.cbor.ReadConfig = .{
        .allowed_tags = &.{},
        .allowed_key_kinds = &.{ .unsigned, .negative, .text },
        .allowed_simple_values = &.{ .boolean, .null_value },
    };
    try expectProfile(Probe, profile, null, &.{ 0xa1, 0x20, 0xf6 });
    try expectProfile(Probe, profile, error.UnexpectedTag, &.{ 0xa1, 0x20, 0xd9, 0xd9, 0xf7, 0x00 });
    try expectProfile(Probe, profile, error.UnexpectedType, &.{ 0xa1, 0x80, 0x00 });
    try expectProfile(Probe, profile, error.UnexpectedToken, &.{ 0xa1, 0x00, 0xf7 });
}

/// The whole strict read and the resumable read agree on `input` for the input cut at every offset: the same error, or equal values.
fn expectSameAtEveryCut(comptime T: type, comptime read_cfg: anytype, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = wholeOutcome(T, .{}, read_cfg, arena, input);
    for (0..input.len + 1) |cut| {
        const got = chunkedOutcome(T, .{}, read_cfg, arena, input, &.{cut});
        switch (whole) {
            .err => |expected| if (got != .err or got.err != expected) {
                std.debug.print("cut {d}: whole {s}, chunks {s}\n", .{ cut, @errorName(expected), if (got == .err) @errorName(got.err) else "a value" });
                return error.TestUnexpectedResult;
            },
            .value => |expected| {
                if (got != .value) {
                    std.debug.print("cut {d}: whole read a value, chunks {s}\n", .{ cut, @errorName(got.err) });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectEqualDeep(expected, got.value);
            },
        }
    }
}

test "a resumable read checks a key's head before its kind, as the whole read does, at every cut" {
    const text_only = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const integers = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .unsigned, .negative } };
    // A head longer than it needs to be, an indefinite key, a float that is not in its shortest width, a tag, :
    // each is refused for its head before the key's kind is judged.
    const keys = [_][]const u8{
        &.{ 0x18, 0x01 },
        &.{ 0x7f, 0x61, 'a', 0xff },
        &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 },
        &.{ 0xc1, 0x61, 'a' },
        &.{ 0xd9, 0xd9, 0xf7, 0x61, 'a' },
        &.{ 0x61, 'a' },
    };
    for (keys) |key| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, 0xa1);
        try input.appendSlice(allocator, key);
        try input.append(allocator, 0x01);
        try expectSameAtEveryCut(ProfileText, text_only, input.items);
        try expectSameAtEveryCut(ProfileText, integers, input.items);
        try expectSameAtEveryCut(ProfileInt, text_only, input.items);
        try expectSameAtEveryCut(ProfileUnion, text_only, input.items);
        try expectSameAtEveryCut(ProfileUnion, integers, input.items);
        try expectSameAtEveryCut(ProfileLabels, text_only, input.items);
        try expectSameAtEveryCut(ProfileLabels, integers, input.items);
    }
    // The error each of them is: the head's, not the kind's.
    try expectRefusedInChunks(ProfileInt, .{}, text_only, error.NonDeterministicEncoding, &.{ 0xa1, 0x18, 0x01, 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, integers, error.NonDeterministicEncoding, &.{ 0xa1, 0x7f, 0x61, 'a', 0xff, 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x01 });
}

test "a resumable read takes an undefined or unassigned simple key as a key of another kind, as the whole read does" {
    // A struct refuses it as an unknown field and a union as a type error; the whole read and the resumable read agree.
    const plain = .{ .mode = zerde.cbor.Mode.strict };
    for ([_][]const u8{ &.{0xf7}, &.{0xf0}, &.{ 0xf8, 0x20 } }) |key| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, 0xa1);
        try input.appendSlice(allocator, key);
        try input.append(allocator, 0x01);
        try expectRefusedInChunks(ProfileText, .{}, plain, error.UnknownField, input.items);
        try expectRefusedInChunks(ProfileUnion, .{}, plain, error.UnexpectedType, input.items);
        try expectSameAtEveryCut(ProfileLabels, plain, input.items);
    }
}

test "a struct key that a profile option refuses is an unknown field to the resumable read, where the whole read reports the option's error" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nulls = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.null_value} };
    const text_or_map = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .text, .map } };
    // A boolean key under a list without booleans; a map key whose own key (an integer) the list refuses.
    const whole_a = wholeOutcome(ProfileText, .{}, nulls, arena, &.{ 0xa1, 0xf4, 0x01 });
    try std.testing.expectEqual(error.UnexpectedToken, whole_a.err);
    const whole_b = wholeOutcome(ProfileText, .{}, text_or_map, arena, &.{ 0xa1, 0xa1, 0x01, 0x01, 0x01 });
    try std.testing.expectEqual(error.UnexpectedType, whole_b.err);
    for (0..6) |cut| {
        const a = chunkedOutcome(ProfileText, .{}, nulls, arena, &.{ 0xa1, 0xf4, 0x01 }, &.{@min(cut, 3)});
        try std.testing.expectEqual(error.UnknownField, a.err);
        const b = chunkedOutcome(ProfileText, .{}, text_or_map, arena, &.{ 0xa1, 0xa1, 0x01, 0x01, 0x01 }, &.{cut});
        try std.testing.expectEqual(error.UnknownField, b.err);
    }
}

test "the pull reader counts each head of a key behind tag 55799 once for max_items" {
    // {55799("a"): 5} has 4 heads; each further tag is one more.
    try expectPullProfile(.{ .max_items = 4 }, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .max_items = 3 }, error.TooManyItems, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .max_items = 6 }, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .max_items = 5 }, error.TooManyItems, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    // Without a tag, as before.
    try expectPullProfile(.{ .max_items = 3 }, null, &.{ 0xa1, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .max_items = 2 }, error.TooManyItems, &.{ 0xa1, 0x61, 'a', 0x05 });
}

test "a key behind a long run of tags is recorded without recursion" {
    // {"x": {[1(1(1(... 0))): 1}}: the skipped map's key is an array holding a long run of tags, which is recorded in
    // its canonical form. A recursion per tag overflows the stack of a Debug build well before this length.
    const run = 200_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81 });
    try input.appendNTimes(allocator, 0xc1, run);
    try input.appendSlice(allocator, &.{ 0x00, 0x01 });
    try expectProfile(Probe, .{}, null, input.items);
    // The same with 55799, which the record leaves out, so the key repeats the key without it.
    var repeated: std.ArrayList(u8) = .empty;
    defer repeated.deinit(allocator);
    try repeated.appendSlice(allocator, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x00, 0x01 });
    try repeated.append(allocator, 0x81);
    for (0..run / 3) |_| try repeated.appendSlice(allocator, &.{ 0xd9, 0xd9, 0xf7 });
    try repeated.appendSlice(allocator, &.{ 0x00, 0x02 });
    try expectProfile(Probe, .{}, error.DuplicateField, repeated.items);
}

test "the pull reader takes a key behind tag 55799 as a repeat of the key without it" {
    const repeats = [_][]const u8{
        &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x02 },
        &.{ 0xa2, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x01, 0x61, 'a', 0x02 },
        &.{ 0xa2, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x00, 0x02 },
        &.{ 0xa2, 0xf9, 0x00, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0xf9, 0x80, 0x00, 0x02 },
    };
    for (repeats) |input| try expectPullProfile(.{}, error.DuplicateField, input);
    // Different keys are read, tagged or not.
    try expectPullProfile(.{}, null, &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'b', 0x02 });
}

test "a Raw item with two faults: the resumable read reports its head, length or limit fault, the whole read the key-order or repeated-key fault before it" {
    const raw = [_]u8{ 0xa1, 0x63, 'r', 'a', 'w' };
    const strict_text = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const strict_booleans = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.boolean} };
    const strict_zero = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Keys out of order, then an integer key the list refuses (R1); keys out of order, then a null the list refuses (R2);
    // keys out of order, then -0.0 (R3); a repeated key, then an integer key the list refuses (R4).
    const r1 = raw ++ [_]u8{ 0xa3, 0x61, 'b', 0x00, 0x61, 'a', 0x00, 0x00, 0x00 };
    const r2 = raw ++ [_]u8{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0xf6 };
    const r3 = raw ++ [_]u8{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0xf9, 0x80, 0x00 };
    const r4 = raw ++ [_]u8{ 0xa3, 0x61, 'a', 0x00, 0x61, 'a', 0x00, 0x00, 0x00 };
    const wholes = [_]anyerror{
        wholeOutcome(ProfileBoxed, .{}, strict_text, arena, &r1).err,
        wholeOutcome(ProfileBoxed, .{}, strict_booleans, arena, &r2).err,
        wholeOutcome(ProfileBoxed, .{}, strict_zero, arena, &r3).err,
        wholeOutcome(ProfileBoxed, .{}, strict_text, arena, &r4).err,
    };
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[0]);
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[1]);
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[2]);
    try std.testing.expectEqual(error.DuplicateField, wholes[3]);
    // The resumable read refuses all four too, at every cut, with the fault its scan meets first.
    for (0..r1.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedType, chunkedOutcome(ProfileBoxed, .{}, strict_text, arena, &r1, &.{cut}).err);
    for (0..r2.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedToken, chunkedOutcome(ProfileBoxed, .{}, strict_booleans, arena, &r2, &.{cut}).err);
    for (0..r3.len + 1) |cut| try std.testing.expectEqual(error.NegativeZero, chunkedOutcome(ProfileBoxed, .{}, strict_zero, arena, &r3, &.{cut}).err);
    for (0..r4.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedType, chunkedOutcome(ProfileBoxed, .{}, strict_text, arena, &r4, &.{cut}).err);
}

// ---- One owner for every value: defaults, a failing end of input, aliased strings, sentinels, unnamed enum values -----------------

/// The formats whose structs name their fields, with an object that names none.
const named_formats = .{
    .{ zerde.json, "{}" },
    .{ zerde.cbor, "\xa0" },
    .{ zerde.msgpack, "\x80" },
    .{ zerde.bson, "\x05\x00\x00\x00\x00" },
    .{ zerde.toml, "" },
    .{ zerde.yaml, "" },
    .{ zerde.zon, ".{}" },
};

const DefaultsInner = struct { label: []const u8 = "inner", names: []const []const u8 = &.{ "x", "yy" } };
const default_number: u32 = 7;
const Defaults = struct {
    name: []const u8 = "none",
    empty: []const u8 = "",
    tags: []const []const u8 = &.{ "a", "bc" },
    pair: [2][]const u8 = .{ "l", "r" },
    number: *const u32 = &default_number,
    inner: DefaultsInner = .{ .label = "given" },
    maybe: ?[]const u8 = "some",
    list: []const DefaultsInner = &.{ .{}, .{ .label = "two" } },
};

test "a default is an owned copy, which free releases, in every format that names its fields" {
    inline for (named_formats) |case| {
        const value = try zerde.parseSlice(case[0], Defaults, allocator, case[1]);
        defer zerde.free(allocator, value);
        try std.testing.expectEqualDeep(Defaults{}, value);
    }
}

fn readRefused(comptime Format: type, comptime T: type, comptime expected: anyerror, comptime input: []const u8) fn (std.mem.Allocator) anyerror!void {
    return struct {
        fn run(failing: std.mem.Allocator) anyerror!void {
            if (zerde.parseSlice(Format, T, failing, input)) |_| return error.TestUnexpectedResult else |err| {
                if (err == error.OutOfMemory) return err;
                try std.testing.expectEqual(expected, err);
            }
        }
    }.run;
}

fn readDefaults(failing: std.mem.Allocator, input: []const u8) !void {
    const value = try zerde.parseSlice(zerde.json, Defaults, failing, input);
    zerde.free(failing, value);
}

test "a read that fails releases the defaults it filled, and so does each allocation that fails" {
    const items = []const Defaults;
    try std.testing.checkAllAllocationFailures(moving_allocator, readRefused(zerde.json, items, error.UnexpectedToken, "[{},5]"), .{});
    try std.testing.checkAllAllocationFailures(moving_allocator, readRefused(zerde.cbor, items, error.UnexpectedType, "\x82\xa0\x05"), .{});
    try std.testing.checkAllAllocationFailures(moving_allocator, readDefaults, .{"{}"});
}

const TextAndDefault = struct { s: []const u8, d: []const u8 = "default" };

test "input after the value is an error that leaks nothing, through every entry point" {
    const cases = .{
        .{ zerde.json, "{\"s\":\"abc\"} x" },
        .{ zerde.cbor, "\xa1\x61s\x63abc\x00" },
        .{ zerde.msgpack, "\x81\xa1s\xa3abc\x00" },
        .{ zerde.bson, "\x10\x00\x00\x00\x02s\x00\x04\x00\x00\x00abc\x00\x00\x00" },
        .{ zerde.bin, "\x03abc\x01d\x00" },
        .{ zerde.toml, "s = \"abc\"\n]" },
        .{ zerde.yaml, "s: [abc\n" },
        .{ zerde.zon, ".{ .s = \"abc\" } x" },
    };
    inline for (cases) |case| {
        const Format = case[0];
        const input: []const u8 = case[1];
        var diagnostic: zerde.Diagnostic = .{};
        try expectAnyError(zerde.parseSlice(Format, TextAndDefault, allocator, input));
        try expectAnyError(zerde.parseSliceWithDiagnostics(Format, TextAndDefault, allocator, input, &diagnostic, .{}, .{}));
        try expectAnyError(Format.parseSlice(TextAndDefault, allocator, input));
        var reader: std.Io.Reader = .fixed(input);
        try expectAnyError(zerde.deserialize(Format, TextAndDefault, allocator, &reader));
        reader = .fixed(input);
        try expectAnyError(zerde.deserializeWithDiagnostics(Format, TextAndDefault, allocator, &reader, &diagnostic, .{}, .{}));
        reader = .fixed(input);
        try expectAnyError(Format.deserialize(TextAndDefault, allocator, &reader));
        if (Format != zerde.bin) {
            try expectAnyError(zerde.value.parseSlice(Format, allocator, input));
            reader = .fixed(input);
            try expectAnyError(zerde.value.deserialize(Format, allocator, &reader));
        }
    }
}

fn expectAnyError(result: anytype) !void {
    if (result) |_| return error.TestUnexpectedResult else |_| {}
}

test "a dynamic value releases an item that its list cannot hold" {
    const read = struct {
        fn run(failing: std.mem.Allocator) !void {
            var value = try zerde.value.parseSlice(zerde.json, failing, "[\"a\",[\"b\"],{\"c\":\"d\"}]");
            value.deinit(failing);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(moving_allocator, read, .{});
}

test "an aliased string or map key with escapes outlives the document it was read from" {
    const T = struct { s: []const u8, m: zerde.SortedMap([]const u8) };
    const cases = .{
        .{ zerde.toml, "s = \"a\\u0041\\n\"\n[m]\n\"k\\u0041\" = \"v\\u0041\"\n" },
        .{ zerde.yaml, "s: \"aA\\n\"\nm:\n  \"kA\\t\": \"vA\\t\"\n" },
    };
    inline for (cases, .{ "", "\t" }) |case, end| {
        // The arena takes each block back, so the bytes of a freed document are written over.
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const value = try zerde.parseSliceAliased(case[0], T, arena, case[1]);
        for (0..64) |_| @memset(try arena.alloc(u8, 32), 0x5a);
        try std.testing.expectEqualStrings("aA\n", value.s);
        try std.testing.expectEqual(@as(usize, 1), value.m.entries.len);
        try std.testing.expectEqualStrings("kA" ++ end, value.m.entries[0].key);
        try std.testing.expectEqualStrings("vA" ++ end, value.m.entries[0].value);
    }
}

test "an aliased read copies a string into a field the caller may write to" {
    const T = struct { s: []u8, c: []const u8 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var input = "{\"s\":\"abc\",\"c\":\"def\"}".*;
    const value = try zerde.parseSliceAliased(zerde.json, T, arena_state.allocator(), &input);
    value.s[0] = 'X';
    try std.testing.expectEqualStrings("Xbc", value.s);
    try std.testing.expectEqual(@as(u8, 'a'), input[6]);
    try std.testing.expectEqual(@intFromPtr(&input) + 16, @intFromPtr(value.c.ptr));
}

test "a wire read of a writable string field keeps the span, so the regions of the documented sizes hold it" {
    const T = struct {
        s: []u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const read = .{ .max_input_bytes = 64, .max_string_len = 32 };
    const sizes = comptime wire.regionSizes(zerde.cbor, T, .{}, read);
    var region: Region = .{};
    const input = "\xa1\x61s\x65hello";
    @memcpy(region.bytes[0..input.len], input);
    const at = 1024;
    var scratch: [sizes.scratch]u8 = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, T, region.bytes[at..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, read);
    try std.testing.expectEqualStrings("hello", try region.memory().bytesOf(decoded.value.s));
    // The span names the input's own bytes: a copy would take output that no size counts.
    try std.testing.expectEqual(@as(u32, input.len - 5), decoded.value.s.offset);
}

test "a hooked wire type takes a string default in a borrowing read" {
    const Inner = struct { a: u8, name: []const u8 = "default" };
    const Holder = struct { inner: wire.Hooked(Inner) };
    var region: Region = .{};
    const input = "{\"inner\":{\"a\":3}}";
    @memcpy(region.bytes[0..input.len], input);
    var fixed = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    var d = try zerde.json.sliceDeserializer(fixed.allocator(), region.bytes[0..input.len], .{});
    defer d.deinit(fixed.allocator());
    d.can_borrow_strings = true;
    d.user_data = region.base();
    const holder = try zerde.typed.deserialize(Holder, fixed.allocator(), &d, .{});
    try std.testing.expectEqualStrings("default", try region.memory().bytesOf(holder.inner.value.name));
}

test "a read writes the sentinel of an array" {
    const T = struct {
        a: [3:0]u8,
        b: [2:7]u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const input = "\xa2\x61a\x43\x01\x02\x03\x61b\x82\x01\x02";
    var dest: [2]T = undefined;
    @memset(std.mem.asBytes(&dest), 0x5a);
    dest[0] = try zerde.parseSlice(zerde.cbor, T, allocator, input);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var decoder = zerde.resumable.Decoder(T, .{}, .{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
    _ = try decoder.feed(input[0..6]);
    _ = try decoder.feed(input[6..]);
    dest[1] = try decoder.finish();
    for (dest) |value| {
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0 }, @as(*const [4]u8, @ptrCast(&value.a)));
        try std.testing.expectEqualSlices(u32, &.{ 1, 2, 7 }, @as(*const [3]u32, @ptrCast(&value.b)));
    }
}

const OpenEnum = enum(u8) { a, _ };

test "a value without a name is written as its number and reads back, in every format" {
    const T = struct { e: OpenEnum, list: []const OpenEnum };
    const value: T = .{ .e = @fromBackingInt(7), .list = &.{ .a, @fromBackingInt(200) } };
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        const back = try zerde.parseSlice(Format, T, allocator, out.written());
        defer zerde.free(allocator, back);
        try std.testing.expectEqualDeep(value, back);
    }
    // A strict read takes the number of a value without a name, and only the name of one that has it.
    try std.testing.expectEqual(@as(OpenEnum, @fromBackingInt(7)), try zerde.cbor.parseSliceWith(OpenEnum, allocator, "\x07", .{}, strict));
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(OpenEnum, allocator, "\x00", .{}, strict));
    try std.testing.expectError(error.InvalidEnumTag, zerde.zon.parseSlice(enum(u8) { a }, allocator, "7"));
}

test "an enum written as its number refuses a name in MessagePack and ZON too" {
    const Coded = enum(u8) {
        a,
        pub const serde = .{ .enum_repr = .integer };
    };
    try std.testing.expectError(error.UnexpectedType, zerde.msgpack.parseSlice(Coded, allocator, "\xa1a"));
    try std.testing.expectError(error.UnexpectedType, zerde.zon.parseSlice(Coded, allocator, ".a"));
    try std.testing.expectEqual(Coded.a, try zerde.msgpack.parseSlice(Coded, allocator, "\x00"));
    try std.testing.expectEqual(Coded.a, try zerde.zon.parseSlice(Coded, allocator, "0"));
}

test "an untagged union reads a value without a name into its non-exhaustive enum" {
    const Alone = union(enum) {
        flag: bool,
        code: OpenEnum,
        pub const serde = .{ .union_repr = .untagged };
    };
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        for ([_]Alone{ .{ .code = @fromBackingInt(7) }, .{ .code = .a }, .{ .flag = true } }) |value| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.serialize(Format, &out.writer, value);
            try std.testing.expectEqual(value, try zerde.parseSlice(Format, Alone, allocator, out.written()));
        }
    }
}

// ---- Memory follows the data that arrived ------------------------------------------------------------------------------------

/// The testing allocator, but it never changes a block in place: whether that works depends on addresses, so two runs of one test
/// can make different numbers of allocations. `checkAllAllocationFailures` needs the same number, and in Zig 0.17.0 it does not
/// see to that itself.
const moving_allocator: std.mem.Allocator = .{ .ptr = allocator.ptr, .vtable = &.{
    .alloc = allocator.vtable.alloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = allocator.vtable.free,
} };

/// An allocator that notes the largest single request.
const PeakAllocator = struct {
    child: std.mem.Allocator,
    largest: usize = 0,

    fn init(child: std.mem.Allocator) PeakAllocator {
        return .{ .child = child };
    }

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Notes a request and says whether to serve it: a request beyond any test's need is refused, not made.
    fn note(self: *PeakAllocator, len: usize) bool {
        self.largest = @max(self.largest, len);
        return len <= 64 * 1024 * 1024;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return if (self.note(len)) self.child.rawAlloc(len, alignment, ra) else null;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return self.note(len) and self.child.rawResize(memory, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return if (self.note(len)) self.child.rawRemap(memory, alignment, len, ra) else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

fn nestedList(comptime depth: usize) type {
    return if (depth == 0) struct { a: [8]u64 } else []const nestedList(depth - 1);
}

test "a head that claims more items than the input holds takes no memory for them" {
    const Big = struct { a: [8]u64 };
    const most = 1024 * 1024;
    // The head is refused, before the item that has the wrong type.
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.cbor, []const bool, allocator, "\x85\x01"));
    {
        var peak: PeakAllocator = .init(allocator);
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.msgpack, []const Big, peak.allocator(), "\xdd\xff\xff\xff\xff"));
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.value.parseSlice(zerde.msgpack, peak.allocator(), "\xdf\xff\xff\xff\xff\xa1a\x00"));
        // Refused at the head, before the first item has any room.
        try std.testing.expectEqual(@as(usize, 0), peak.largest);
        // Items that the input has a byte for each, and no more.
        var claim: [65536]u8 = @splat(0x00);
        claim[0..5].* = .{ 0xdd, 0x00, 0x00, 0xff, 0xfb };
        if (zerde.parseSlice(zerde.msgpack, []const Big, peak.allocator(), &claim)) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.OutOfMemory);
        try std.testing.expect(peak.largest <= most);
    }
    {
        var peak: PeakAllocator = .init(allocator);
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.bin, []const Big, peak.allocator(), "\xff\xff\xff\xff\x0f"));
        try std.testing.expect(peak.largest <= most);
    }
    {
        // 63 nested arrays, each of which claims every byte that is left.
        var peak: PeakAllocator = .init(allocator);
        const input = try allocator.alloc(u8, 65536);
        defer allocator.free(input);
        @memset(input, 0x00);
        for (0..63) |level| {
            const at = level * 3;
            input[at] = 0x99;
            std.mem.writeInt(u16, input[at + 1 ..][0..2], @intCast(input.len - at - 3), .big);
        }
        if (zerde.parseSlice(zerde.cbor, nestedList(63), peak.allocator(), input)) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.OutOfMemory);
        try std.testing.expect(peak.largest <= most);
    }
    {
        const Item = struct {
            a: [2048]u8,
            pub const serde = .{ .deny_unknown_fields = true };
        };
        var peak: PeakAllocator = .init(allocator);
        var arena_state = std.heap.ArenaAllocator.init(peak.allocator());
        defer arena_state.deinit();
        var decoder = zerde.resumable.Decoder([]const Item, .{}, .{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
        try std.testing.expectError(error.UnexpectedType, decoder.feed("\x9a\x00\xff\xff\x00\x00"));
        try std.testing.expect(peak.largest <= most);
    }
}

test "the binary format holds a list of items without size to its input limit" {
    const Nothing = struct {};
    try std.testing.expectEqual(@as(usize, 1000), (try zerde.parseSlice(zerde.bin, []const Nothing, allocator, "\xe8\x07")).len);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSlice(zerde.bin, []const Nothing, allocator, "\xff\xff\xff\xff\x0f"));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSliceWith(zerde.bin, []const Nothing, allocator, "\xe8\x07", .{}, .{ .max_input_bytes = 999 }));
}

test "a list that grows as it is read has every item, whole and in chunks" {
    const Item = struct {
        a: u32,
        b: [4]u64,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const count = if (@sizeOf(usize) > 4) 100_000 else 20_000;
    const items = try allocator.alloc(Item, count);
    defer allocator.free(items);
    for (items, 0..) |*item, i| item.* = .{ .a = @intCast(i), .b = @splat(i * 7) };
    inline for (.{ zerde.cbor, zerde.msgpack, zerde.bin }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, items, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const whole = try zerde.parseSlice(Format, []const Item, allocator, out.written());
        defer zerde.free(allocator, whole);
        try std.testing.expectEqualSlices(Item, items, whole);
        if (Format != zerde.cbor) continue;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var decoder = zerde.resumable.Decoder([]const Item, .{}, .{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
        var prng = std.Random.DefaultPrng.init(7);
        var at: usize = 0;
        while (at < out.written().len) {
            const n = @min(prng.random().intRangeAtMost(usize, 1, 40_000), out.written().len - at);
            _ = try decoder.feed(out.written()[at..][0..n]);
            at += n;
        }
        try std.testing.expectEqualSlices(Item, items, try decoder.finish());
    }
    // A sorted map grows the same way.
    const Map = zerde.SortedMap([64]u8);
    var map_items: std.ArrayList(Map.Entry) = .empty;
    defer map_items.deinit(allocator);
    var names: [2000][4]u8 = undefined;
    for (&names, 0..) |*name, i| {
        _ = try std.fmt.bufPrint(name, "{d:0>4}", .{i});
        try map_items.append(allocator, .{ .key = name, .value = @splat(@truncate(i)) });
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, Map{ .entries = map_items.items }, .{}, .{ .deterministic = true });
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const whole = try zerde.parseSlice(zerde.cbor, Map, arena_state.allocator(), out.written());
    try std.testing.expectEqualDeep(map_items.items, whole.entries);
    var decoder = zerde.resumable.Decoder(Map, .{}, .{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
    _ = try decoder.feed(out.written()[0..70_001]);
    _ = try decoder.feed(out.written()[70_001..]);
    try std.testing.expectEqualDeep(map_items.items, (try decoder.finish()).entries);
}

test "a resumable wire read allocates a long list once, so a region of the documented size holds it" {
    const Item = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 1 } } };
    };
    const T = struct {
        items: []const Item,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .items = .{ .max_len = 10_000 } } };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_items = 40_000, .max_string_len = 8, .max_input_bytes = 200_000 };
    const sizes = comptime wire.resumableRegionSizes(T, .{}, read);
    // 10,000 spans take 80 KB, more than the first allocation of a list that grows.
    const items: [10_000]Item = @splat(.{ .s = "x" });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, T{ .items = &items }, .{}, .{ .deterministic = true });
    const region = try allocator.alignedAlloc(u8, .@"16", sizes.output);
    defer allocator.free(region);
    var decoder: wire.Resumable(T, .{}, read) = undefined;
    decoder.init(region, @intFromPtr(region.ptr));
    _ = try decoder.feed(out.written());
    try std.testing.expectEqual(@as(u32, 10_000), (try decoder.finish()).value.items.len);
}

test "growing a list loses no item when an allocation fails" {
    const read = struct {
        fn run(failing: std.mem.Allocator, input: []const u8) !void {
            const value = try zerde.parseSlice(zerde.msgpack, []const struct { s: []const u8, pad: [40_000]u8 }, failing, input);
            zerde.free(failing, value);
        }
    }.run;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // Five items of 40 KB, whose first allocation has room for one of them and then for more.
    try out.writer.writeAll("\x95");
    for (0..5) |_| {
        try out.writer.writeAll("\x82\xa1s\xa2hi\xa3pad\xc5\x9c\x40");
        try out.writer.splatByteAll('x', 40_000);
    }
    try std.testing.checkAllAllocationFailures(moving_allocator, read, .{out.written()});
}

// ---- Resumable reads and writes: names as they are on the wire, and what JSON cannot render ------------------------------------------

const long_variant_name: [200]u8 = @splat('o');
const RenamedUnion = union(enum) {
    maxRetryCount: u8,
    other: u8,
    plainVariantName,
    pub const serde = .{ .rename_all = .snake_case, .fields = .{ .other = .{ .rename = @as([]const u8, &long_variant_name) } } };
};

test "a resumable read and write size their buffers by a union's names on the wire" {
    const T = struct {
        list: []const RenamedUnion,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const value: T = .{ .list = &.{ .{ .maxRetryCount = 3 }, .{ .other = 4 }, .plainVariantName } };
    const read = .{ .mode = zerde.cbor.Mode.strict, .max_items = 64, .max_string_len = 256, .max_input_bytes = 1024 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    const input = out.written();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len) |cut| {
        var decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        try std.testing.expectEqualDeep(value, try decoder.finish());
        inline for (.{ wire.Resumable, wire.StreamResumable }, .{ comptime wire.resumableRegionSizes(T, .{}, read).output, comptime wire.streamRegionSizes(T, .{}, read).output }) |Reading, output| {
            var region: Region = .{};
            var wired: Reading(T, .{}, read) = undefined;
            wired.init(region.bytes[0..output], region.base());
            _ = try wired.feed(input[0..cut]);
            _ = try wired.feed(input[cut..]);
            const items = (try wired.finish()).value.list;
            try std.testing.expectEqual(@as(u32, 3), items.len);
        }
    }
    // A key as long as the name and not the name, and one longer than every name.
    var decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
    try std.testing.expectError(error.InvalidEnumTag, decoder.feed("\xa1\x64list\x81\xa1\x78\xc8" ++ &@as([200]u8, @splat('X'))));
    decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
    try std.testing.expectEqual(false, try decoder.feed("\xa1\x64list\x81\xa1\x78\xc8" ++ &@as([150]u8, @splat('X'))));

    inline for (.{ zerde.cbor, zerde.json }, .{ .{ .deterministic = true }, .{} }) |Format, format_cfg| {
        const Writer = zerde.resumable.Writer(Format, T, .{}, format_cfg);
        var writer = Writer.init();
        var window: [Writer.min_window]u8 = undefined;
        var whole: std.Io.Writer.Allocating = .init(allocator);
        defer whole.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 100) return error.TestUnexpectedResult;
            const filled = try writer.fill(value, &window);
            try whole.writer.writeAll(window[0..filled.len]);
            if (filled.done) break;
        }
        var expected: std.Io.Writer.Allocating = .init(allocator);
        defer expected.deinit();
        try zerde.serializeWith(Format, &expected.writer, value, .{}, format_cfg);
        try std.testing.expectEqualStrings(expected.written(), whole.written());
    }
}

test "a render refuses a simple value that JSON does not have" {
    for ([_][]const u8{ "\xf7", "\xf0", "\xf8\xff", "\x81\xf7", "\xa1\x61a\xe0" }) |stored| {
        var render = zerde.resumable.Render(.{}).init();
        var window: [256]u8 = undefined;
        try std.testing.expectError(error.UnexpectedToken, render.fill(stored, &window));
    }
    var render = zerde.resumable.Render(.{}).init();
    var window: [256]u8 = undefined;
    const filled = try render.fill("\x83\xf4\xf5\xf6", &window);
    try std.testing.expectEqualStrings("[false,true,null]", window[0..filled.len]);
}

test "a resumable read takes a config of the named type" {
    const read: zerde.cbor.ReadConfig = .{ .mode = .strict };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var decoder = zerde.resumable.Decoder([]const []const u8, .{}, read).init(.{}, arena_state.allocator());
    _ = try decoder.feed("\x81\x62ab");
    try std.testing.expectEqualStrings("ab", (try decoder.finish())[0]);
}

// ---- ZON: nesting, text and numbers of untrusted documents -----------------------------------------------------------------------

fn pieceRepeated(comptime piece: []const u8, count: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, piece.len * count);
    for (0..count) |i| @memcpy(bytes[i * piece.len ..][0..piece.len], piece);
    return bytes;
}

test "a ZON document is refused before its nesting reaches the stack of Zig's parser" {
    const pieces = .{ ".{", "-", "- ", "!", "?", "&", "*", "[]", "(", "try ", "if(1) ", "fn()", "x[", "a(", "1+(", "~", "{", "x.{", "for(x) ", "while(x) ", "comptime ", "return ", "switch(", "asm(", "1 orelse (", "a,(", "|a", ".{.a=", "union{a:", "error{", "@a(", "x:{", "nosuspend " };
    inline for (pieces) |piece| {
        const input = try pieceRepeated(piece, 250_000);
        defer allocator.free(input);
        try expectAnyError(zerde.value.parseSlice(zerde.zon, allocator, input));
    }
    inline for (.{ .{ 127, null }, .{ 128, null }, .{ 129, error.ZonNestingTooDeep } }) |case| {
        const open = try pieceRepeated(".{", case[0]);
        defer allocator.free(open);
        const close = try pieceRepeated("}", case[0]);
        defer allocator.free(close);
        const input = try std.mem.concat(allocator, u8, &.{ open, close });
        defer allocator.free(input);
        if (@as(?anyerror, case[1])) |expected| {
            var diagnostic: zerde.Diagnostic = .{};
            try std.testing.expectError(expected, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, input, &diagnostic, .{}, .{}));
            try std.testing.expectEqual(@as(?usize, 257), diagnostic.location.offset);
            try std.testing.expectEqual(@as(?usize, 258), diagnostic.location.column);
        } else {
            var value = try zerde.value.parseSlice(zerde.zon, allocator, input);
            value.deinit(allocator);
        }
    }
    // Breadth is no depth: negative numbers, siblings and comments of any count.
    const wide = try pieceRepeated("-1, .{ -2.5 }, .a,\n// c\n", 1000);
    defer allocator.free(wide);
    const input = try std.mem.concat(allocator, u8, &.{ ".{", wide, "}" });
    defer allocator.free(input);
    var value = try zerde.value.parseSlice(zerde.zon, allocator, input);
    defer value.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3000), value.array.len);
}

test "a ZON number literal is held to 16 KiB, in a skipped member too, before Zig's parser reads it" {
    inline for (.{ .{ 16 * 1024, {} }, .{ 16 * 1024 + 1, error.InvalidNumber } }) |case| {
        const digits = try pieceRepeated("9", case[0]);
        defer allocator.free(digits);
        const input = try std.mem.concat(allocator, u8, &.{ ".{ .a = -", digits, " }" });
        defer allocator.free(input);
        var diagnostic: zerde.Diagnostic = .{};
        const read = zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, input, &diagnostic, .{}, .{});
        if (@TypeOf(case[1]) == void) {
            _ = try read;
        } else {
            try std.testing.expectError(case[1], read);
            try std.testing.expectEqual(@as(?usize, 9), diagnostic.location.offset);
        }
    }
}

test "random ZON and Zig tokens end in a value or an error" {
    const tokens = [_][]const u8{
        ".{", "}",  "{",       "(",      ")",    "[",       "]",      "-",         "!",       "?",     "&",      "*",    "**",      "[*]",  "[]",  "~",      "=",     ",",      ".",       ".a",
        "=>", ":",  ";",       "|",      "||",   "|x|",     "try ",   "if(",       "else ",   "for(",  "while(", "fn(",  "switch(", "x",    "1",   "0x1p4",  "\"s\"", "'c'",    "\\\\m\n", "// c\n",
        "+",  "++", "orelse ", "catch ", "and ", "return ", "break ", "comptime ", "struct{", "enum{", "union{", "asm(", "const ",  "var ", "@a(", "error{", "test{", "defer ", "a:{",     "null",
    };
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..10_000) |_| {
        input.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 400)) |_| try input.appendSlice(allocator, tokens[random.uintLessThan(usize, tokens.len)]);
        if (zerde.value.parseSlice(zerde.zon, allocator, input.items)) |parsed| {
            var value = parsed;
            value.deinit(allocator);
        } else |_| {}
    }
}

test "ZON text is UTF-8 and ZON bytes are any bytes" {
    const Text = struct { s: []const u8 = "" };
    // As a raw byte, and written with an escape.
    inline for (.{ ".{ .s = \"\xff\" }", ".{ .s = \"\\xff\" }", ".{ .@\"\\xff\" = 1 }", ".{ .other = \"\xff\" }", ".{ .s = .@\"\\xff\" }" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.zon, Text, allocator, input));
        try std.testing.expectError(error.InvalidUtf8, zerde.value.parseSlice(zerde.zon, allocator, input));
    }
    try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.zon, []const []const u8, allocator, ".{ \"a\", \"\\xff\" }"));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serialize(zerde.zon, &out.writer, Text{ .s = "\xff" }));

    const Bytes = struct { a: [2]u8, b: zerde.ByteString };
    const bytes: Bytes = .{ .a = .{ 0xff, 0x00 }, .b = .{ .bytes = "\xff\x00" } };
    out.clearRetainingCapacity();
    try zerde.serialize(zerde.zon, &out.writer, bytes);
    const back = try zerde.parseSlice(zerde.zon, Bytes, allocator, out.written());
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(bytes, back);
}

test "a ZON number beyond the range of a double is refused in a dynamic value" {
    try std.testing.expectError(error.FloatOutOfRange, zerde.value.parseSlice(zerde.zon, allocator, "1e999"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.value.parseSlice(zerde.zon, allocator, ".{ -1e400 }"));
    try std.testing.expectEqual(std.math.inf(f64), (try zerde.value.parseSlice(zerde.zon, allocator, "inf")).float);
}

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
        try std.testing.expectError(error.UnsupportedExtensionType, zerde.value.parseSlice(zerde.msgpack, allocator, input));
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
        "\x09at\x00" ++ &@as([8]u8, @splat(2)), // datetime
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
        try std.testing.expectError(error.UnsupportedBsonType, zerde.value.parseSlice(zerde.bson, allocator, document));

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
    const limit: zerde.bin.ReadConfig = .{ .max_input_bytes = 200 * @sizeOf(usize) + 10 };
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

// ---- Large structs compile -----------------------------------------------------------------------------------------------------

/// A struct of `count` optional integers with names of 40 bytes, in camel case.
fn WideStruct(comptime count: usize) type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var names: [count][]const u8 = undefined;
        for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("aFieldWithALongNameInCamelCaseNumber{d:0>4}", .{i});
        const types: [count]type = @splat(?u32);
        return @Struct(.auto, null, &names, &types, &@splat(.{}));
    }
}

test "a struct of 150 long names with rename_all is read and written in every format" {
    const Wide = WideStruct(150);
    var value: Wide = undefined;
    inline for (@typeInfo(Wide).@"struct".field_names, 0..) |name, i| @field(value, name) = i;
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, value, .{ .rename_all = .snake_case }, .{});
        try std.testing.expectEqual(value, try zerde.parseSliceWith(Format, Wide, allocator, out.written(), .{ .rename_all = .snake_case }, .{}));
    }
}

test "a struct of 60 long names that declares rename_all is read and written in every format" {
    // A declared type cannot be generated, so the fields are spelled out.
    const Wide = struct {
        aFieldWithALongNameInCamelCaseNumber00: u32 = 0,
        aFieldWithALongNameInCamelCaseNumber01: u32 = 1,
        aFieldWithALongNameInCamelCaseNumber02: u32 = 2,
        aFieldWithALongNameInCamelCaseNumber03: u32 = 3,
        aFieldWithALongNameInCamelCaseNumber04: u32 = 4,
        aFieldWithALongNameInCamelCaseNumber05: u32 = 5,
        aFieldWithALongNameInCamelCaseNumber06: u32 = 6,
        aFieldWithALongNameInCamelCaseNumber07: u32 = 7,
        aFieldWithALongNameInCamelCaseNumber08: u32 = 8,
        aFieldWithALongNameInCamelCaseNumber09: u32 = 9,
        aFieldWithALongNameInCamelCaseNumber10: u32 = 10,
        aFieldWithALongNameInCamelCaseNumber11: u32 = 11,
        aFieldWithALongNameInCamelCaseNumber12: u32 = 12,
        aFieldWithALongNameInCamelCaseNumber13: u32 = 13,
        aFieldWithALongNameInCamelCaseNumber14: u32 = 14,
        aFieldWithALongNameInCamelCaseNumber15: u32 = 15,
        aFieldWithALongNameInCamelCaseNumber16: u32 = 16,
        aFieldWithALongNameInCamelCaseNumber17: u32 = 17,
        aFieldWithALongNameInCamelCaseNumber18: u32 = 18,
        aFieldWithALongNameInCamelCaseNumber19: u32 = 19,
        aFieldWithALongNameInCamelCaseNumber20: u32 = 20,
        aFieldWithALongNameInCamelCaseNumber21: u32 = 21,
        aFieldWithALongNameInCamelCaseNumber22: u32 = 22,
        aFieldWithALongNameInCamelCaseNumber23: u32 = 23,
        aFieldWithALongNameInCamelCaseNumber24: u32 = 24,
        aFieldWithALongNameInCamelCaseNumber25: u32 = 25,
        aFieldWithALongNameInCamelCaseNumber26: u32 = 26,
        aFieldWithALongNameInCamelCaseNumber27: u32 = 27,
        aFieldWithALongNameInCamelCaseNumber28: u32 = 28,
        aFieldWithALongNameInCamelCaseNumber29: u32 = 29,
        aFieldWithALongNameInCamelCaseNumber30: u32 = 30,
        aFieldWithALongNameInCamelCaseNumber31: u32 = 31,
        aFieldWithALongNameInCamelCaseNumber32: u32 = 32,
        aFieldWithALongNameInCamelCaseNumber33: u32 = 33,
        aFieldWithALongNameInCamelCaseNumber34: u32 = 34,
        aFieldWithALongNameInCamelCaseNumber35: u32 = 35,
        aFieldWithALongNameInCamelCaseNumber36: u32 = 36,
        aFieldWithALongNameInCamelCaseNumber37: u32 = 37,
        aFieldWithALongNameInCamelCaseNumber38: u32 = 38,
        aFieldWithALongNameInCamelCaseNumber39: u32 = 39,
        aFieldWithALongNameInCamelCaseNumber40: u32 = 40,
        aFieldWithALongNameInCamelCaseNumber41: u32 = 41,
        aFieldWithALongNameInCamelCaseNumber42: u32 = 42,
        aFieldWithALongNameInCamelCaseNumber43: u32 = 43,
        aFieldWithALongNameInCamelCaseNumber44: u32 = 44,
        aFieldWithALongNameInCamelCaseNumber45: u32 = 45,
        aFieldWithALongNameInCamelCaseNumber46: u32 = 46,
        aFieldWithALongNameInCamelCaseNumber47: u32 = 47,
        aFieldWithALongNameInCamelCaseNumber48: u32 = 48,
        aFieldWithALongNameInCamelCaseNumber49: u32 = 49,
        aFieldWithALongNameInCamelCaseNumber50: u32 = 50,
        aFieldWithALongNameInCamelCaseNumber51: u32 = 51,
        aFieldWithALongNameInCamelCaseNumber52: u32 = 52,
        aFieldWithALongNameInCamelCaseNumber53: u32 = 53,
        aFieldWithALongNameInCamelCaseNumber54: u32 = 54,
        aFieldWithALongNameInCamelCaseNumber55: u32 = 55,
        aFieldWithALongNameInCamelCaseNumber56: u32 = 56,
        aFieldWithALongNameInCamelCaseNumber57: u32 = 57,
        aFieldWithALongNameInCamelCaseNumber58: u32 = 58,
        aFieldWithALongNameInCamelCaseNumber59: u32 = 59,
        pub const serde = .{ .rename_all = .snake_case };
    };
    const value: Wide = .{};
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        try std.testing.expectEqual(value, try zerde.parseSlice(Format, Wide, allocator, out.written()));
    }
}

// ---- wire layout and WebAssembly: defaults, padding, spans that alias, empty descriptors ----------------------------

const wd_long: [4000]u8 = @splat('t');
const wd_name: [400]u8 = @splat('n');

const WdInner = struct { label: []const u8 = "in", nums: []const u16 = &.{ 7, 8 } };
const WdItem = struct {
    name: []const u8 = &wd_name,
    tags: []const []const u8 = &.{ "a", "bb" },
    inner: WdInner = .{ .label = "deep", .nums = &.{9} },
    blob: zerde.ByteString = .{ .bytes = "xyz" },
};
const WdMsg = struct {
    title: []const u8 = &wd_long,
    ids: []const u32 = &.{ 1, 2, 3 },
    inners: [2]WdInner = @splat(.{}),
    extra: ?WdInner = .{},
    items: []const WdItem = &.{},
};
const wd_serde = .{ .deny_unknown_fields = true };
const wd_read = .{ .mode = zerde.cbor.Mode.strict, .max_items = 20, .max_string_len = 16, .max_input_bytes = 64 };
const wd_json_read = .{ .max_items = 20, .max_string_len = 16, .max_input_bytes = 128 };
const wd_expected: WdMsg = .{ .items = &@as([16]WdItem, @splat(.{})) };
const wd_cbor_input = "\xa1\x65items\x90" ++ @as([16]u8, @splat(0xa0));
const wd_json_input = "{\"items\":[{},{},{},{},{},{},{},{},{},{},{},{},{},{},{},{}]}";

/// The wire value of a defaults read holds `wd_expected` with every span inside the input or the output, and writes back.
fn expectWireDefaults(memory: zerde.wire.Memory, value: zerde.wire.Wire(WdMsg)) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualDeep(wd_expected, try zerde.wire.fromWire(WdMsg, null, arena, memory, value));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // `encode` counts the elements of the defaults, which the read's `max_items` does not.
    const encode_limits = .{ .max_items = 256 };
    const rebuild = try arena.alloc(u8, zerde.wire.encodeArenaSize(zerde.cbor, WdMsg, wd_serde, encode_limits));
    var rebuild_arena = std.heap.FixedBufferAllocator.init(rebuild);
    try zerde.wire.encode(zerde.cbor, WdMsg, &rebuild_arena, memory, value, &out.writer, wd_serde, .{}, encode_limits);
    const back = try zerde.cbor.parseSliceWith(WdMsg, arena, out.written(), wd_serde, .{});
    try std.testing.expectEqualDeep(wd_expected, back);
}

fn expectWireDefaultsIn(comptime Format: type, comptime read_cfg: anytype, input: []const u8) !void {
    var region: [64 * 1024]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    const base = @intFromPtr(&region);
    const sizes = comptime zerde.wire.regionSizes(Format, WdMsg, wd_serde, read_cfg);
    const output = region[1024..][0..sizes.output];
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const into = try zerde.wire.decodeInto(Format, WdMsg, output, &scratch, base, region[0..input.len], wd_serde, read_cfg);
    try expectWireDefaults(.{ .base = base, .regions = &.{ region[0..input.len], output } }, into.value);

    const bound = comptime zerde.wire.maxArenaSize(Format, WdMsg, wd_serde, read_cfg);
    var arena = std.heap.FixedBufferAllocator.init(region[1024..][0..bound]);
    const value = try zerde.wire.decode(Format, WdMsg, &arena, base, region[0..input.len], wd_serde, read_cfg);
    try expectWireDefaults(.{ .base = base, .regions = &.{ region[0..input.len], arena.buffer } }, value);
}

test "a declared default in a wire read is copied into the output, within regions of exactly the stated sizes" {
    try expectWireDefaultsIn(zerde.cbor, wd_read, wd_cbor_input);
    try expectWireDefaultsIn(zerde.json, wd_json_read, wd_json_input);

    var region: [64 * 1024]u8 align(16) = undefined;
    const sizes = comptime zerde.wire.resumableRegionSizes(WdMsg, wd_serde, wd_read);
    var decoder: zerde.wire.Resumable(WdMsg, wd_serde, wd_read) = undefined;
    decoder.init(region[0..sizes.output], @intFromPtr(&region));
    for (wd_cbor_input) |byte| _ = try decoder.feed(&.{byte});
    const decoded = try decoder.finish();
    try expectWireDefaults(.{ .base = @intFromPtr(&region), .regions = &.{region[0..sizes.output]} }, decoded.value);
}

const WdChecked = struct {
    rows: []const WdInner = &@as([20]WdInner, @splat(.{})),

    pub fn check(self: @This()) !void {
        if (self.rows.len != 20) return error.BadRows;
    }
};

const WdCheckedRows = struct {
    rows: []const WdDefaulted,

    pub fn check(self: @This()) !void {
        if (self.rows.len == 0) return error.BadRows;
    }
};
const WdDefaulted = struct { inners: []const WdInner = &@as([32]WdInner, @splat(.{})) };

test "the rebuild of a check has room for the lists of a default" {
    const cfg = .{ .max_items = 4, .max_string_len = 16, .mode = zerde.cbor.Mode.strict };
    var region: [64 * 1024]u8 align(16) = undefined;
    region[0] = 0xa0;
    const sizes = comptime zerde.wire.regionSizes(zerde.cbor, WdChecked, wd_serde, cfg);
    const output = region[16..][0..sizes.output];
    const into = try zerde.wire.decodeInto(zerde.cbor, WdChecked, output, &.{}, @intFromPtr(&region), region[0..1], wd_serde, cfg);
    try std.testing.expectEqual(@as(u32, 20), into.value.rows.len);

    // The defaults of the elements of a list that draws on `max_items`.
    const input = "\xa1\x64rows\x8f" ++ @as([15]u8, @splat(0xa0));
    @memcpy(region[0..input.len], input);
    const row_cfg = .{ .max_items = 18, .max_string_len = 16, .mode = zerde.cbor.Mode.strict };
    const row_sizes = comptime zerde.wire.regionSizes(zerde.cbor, WdCheckedRows, wd_serde, row_cfg);
    const rows = try zerde.wire.decodeInto(zerde.cbor, WdCheckedRows, region[64..][0..row_sizes.output], &.{}, @intFromPtr(&region), region[0..input.len], wd_serde, row_cfg);
    try std.testing.expectEqual(@as(u32, 15), rows.value.rows.len);
}

const WdPad = struct { a: u8, b: u32 };
const WdChoice = union(enum) { none, small: u8, big: u32 };
const WdHolder = struct { a: u8 = 1, o: ?u32 = null, u: WdChoice = .none, p: WdPad = .{ .a = 1, .b = 2 } };
const WdPads = struct { list: []const WdHolder, map: zerde.SortedMap(WdPad) };

/// The wire form with every byte that no member holds zero.
fn zeroedHolder(a: u8, o: ?u32, u: WdChoice, p: WdPad) zerde.wire.Wire(WdHolder) {
    var out: zerde.wire.Wire(WdHolder) = undefined;
    @memset(std.mem.asBytes(&out), 0);
    out.a = a;
    if (o) |present| {
        out.o.present = 1;
        out.o.value = present;
    }
    out.u.tag = @backingInt(std.meta.activeTag(u));
    if (u == .small) out.u.payload.small = u.small;
    out.p.a = p.a;
    out.p.b = p.b;
    return out;
}

fn expectZeroPadding(memory: zerde.wire.Memory, value: zerde.wire.Wire(WdPads)) !void {
    const Wire = zerde.wire.Wire;
    const list = try memory.listOf(Wire(WdHolder), value.list);
    const expected = [_]Wire(WdHolder){
        zeroedHolder(1, null, .none, .{ .a = 1, .b = 2 }),
        zeroedHolder(2, null, .none, .{ .a = 3, .b = 4 }),
        zeroedHolder(1, 5, .{ .small = 6 }, .{ .a = 1, .b = 2 }),
    };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), std.mem.sliceAsBytes(list));
    const entries = try memory.listOf(Wire(zerde.SortedMap(WdPad).Entry), value.map.entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0, 8, 0, 0, 0 }, std.mem.asBytes(&entries[0].value));
}

test "no padding of a wire read keeps what the region held" {
    const json_input =
        \\{"list":[{},{"a":2,"o":null,"u":"none","p":{"a":3,"b":4}},{"o":5,"u":{"small":6}}],"map":{"k":{"a":7,"b":8}}}
    ;
    var typed_arena = std.heap.ArenaAllocator.init(allocator);
    defer typed_arena.deinit();
    const value = try zerde.json.parseSliceWith(WdPads, typed_arena.allocator(), json_input, wd_serde, .{});
    var cbor_out = try writeCbor(value, wd_serde, .{ .deterministic = true });
    defer cbor_out.deinit();
    const wd_strict = .{ .mode = zerde.cbor.Mode.strict, .max_items = 64, .max_string_len = 16 };

    var region: [16 * 1024]u8 align(16) = undefined;
    const base = @intFromPtr(&region);
    const memory: zerde.wire.Memory = .{ .base = base, .regions = &.{&region} };
    inline for (.{ zerde.json, zerde.cbor }, .{ json_input, cbor_out.written() }) |Format, input| {
        @memset(&region, 0x53);
        @memcpy(region[0..input.len], input);
        var arena = std.heap.FixedBufferAllocator.init(region[1024..]);
        const read = if (Format == zerde.cbor) wd_strict else .{ .max_items = 64, .max_string_len = 16 };
        try expectZeroPadding(memory, try zerde.wire.decode(Format, WdPads, &arena, base, region[0..input.len], wd_serde, read));
    }

    @memset(&region, 0x53);
    var decoder: zerde.wire.Resumable(WdPads, wd_serde, wd_strict) = undefined;
    decoder.init(&region, base);
    _ = try decoder.feed(cbor_out.written());
    try expectZeroPadding(memory, (try decoder.finish()).value);
}

test "the root of a wire read keeps no padding" {
    const zero = @as([3]u8, @splat(0));
    var region: [1024]u8 align(16) = undefined;
    const input = "{\"a\":1,\"b\":2}";
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[64..]);
    const decoded = try zerde.wire.decode(zerde.json, WdPad, &arena, @intFromPtr(&region), region[0..input.len], .{}, .{});
    try std.testing.expectEqualSlices(u8, &zero, std.mem.asBytes(&decoded)[1..4]);

    const wd_strict = .{ .mode = zerde.cbor.Mode.strict };
    const serde = .{ .deny_unknown_fields = true };
    var decoder: zerde.wire.Resumable(WdPad, serde, wd_strict) = undefined;
    decoder.init(&region, @intFromPtr(&region));
    _ = try decoder.feed("\xa2\x61a\x01\x61b\x02");
    _ = try decoder.finish();
    // Where the value is read, before it is returned by value: all of it, before the first chunk.
    var region_arena = std.heap.FixedBufferAllocator.init(&region);
    const sink: zerde.wire.WireSink = .{ .base = 0, .memory = .{ .base = 0, .regions = &.{} }, .arena = &region_arena };
    const Reading = zerde.resumable.Reading(zerde.wire.WireSink, WdPad, serde, wd_strict, false);
    var reading: Reading = undefined;
    @memset(std.mem.asBytes(&reading), 0x53);
    reading = Reading.init(sink, region_arena.allocator());
    try std.testing.expectEqualSlices(u8, &@as([@sizeOf(zerde.wire.Wire(WdPad))]u8, @splat(0)), std.mem.asBytes(&reading.dest));
}

test "the wire sink and toWire zero every byte they do not set" {
    const Wire = zerde.wire.Wire;
    var region: [256]u8 align(16) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&region);
    const sink: zerde.wire.WireSink = .{ .base = @intFromPtr(&region), .memory = .{ .base = @intFromPtr(&region), .regions = &.{&region} }, .arena = &arena };
    const zero = @as([64]u8, @splat(0));
    const dirty = struct {
        fn make(comptime T: type) T {
            var out: T = undefined;
            @memset(std.mem.asBytes(&out), 0x53);
            return out;
        }
    };
    var some = dirty.make(Wire(?WdPad));
    _ = sink.someDest(?WdPad, &some, true);
    try std.testing.expectEqual(@as(u8, 1), some.present);
    some.present = 0;
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(?WdPad))], std.mem.asBytes(&some));
    var absent = dirty.make(Wire(?WdPad));
    try sink.none(?WdPad, &absent);
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(?WdPad))], std.mem.asBytes(&absent));
    var chosen = dirty.make(Wire(WdChoice));
    _ = sink.unionDest(WdChoice, "small", &chosen, true);
    try std.testing.expectEqual(@as(u8, 1), chosen.tag);
    chosen.tag = 0;
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(WdChoice))], std.mem.asBytes(&chosen));
    var bare = dirty.make(Wire(WdChoice));
    try sink.unionVoid(WdChoice, "none", &bare);
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(WdChoice))], std.mem.asBytes(&bare));

    @memset(&region, 0x53);
    const items = try zerde.wire.toWire([]const WdPad, arena.allocator(), @intFromPtr(&region), &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } });
    const bytes = try sink.memory.resolve(items, 8, 4);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0 }, bytes);
}

const WdNode = struct { kids: []const WdNode };

test "fromWire with no read limits stops at 128 open containers, which a span that names itself would pass" {
    var region: [4096]u8 align(16) = undefined;
    const base = @intFromPtr(&region);
    const memory: zerde.wire.Memory = .{ .base = base, .regions = &.{&region} };
    const nodes: [*]zerde.wire.Wire(WdNode) = @ptrCast(&region);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 64 nodes and their lists are 128 containers, one node more is past it.
    for (0..65) |index| nodes[index] = .{ .kids = .{ .offset = @intCast((index + 1) * @sizeOf(zerde.wire.Wire(WdNode))), .len = 1 } };
    nodes[63].kids = .{ .offset = 0, .len = 0 };
    _ = try zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]);
    nodes[63].kids = .{ .offset = 64 * @sizeOf(zerde.wire.Wire(WdNode)), .len = 1 };
    nodes[64].kids = .{ .offset = 0, .len = 0 };
    try std.testing.expectError(error.WireNestingTooDeep, zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]));
    nodes[0].kids = .{ .offset = 0, .len = 1 };
    try std.testing.expectError(error.WireNestingTooDeep, zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]));
}

test "an empty descriptor with a null pointer is empty input to every wasm parse" {
    const Empty = struct {};
    const nothing: zerde.wasm.Slice = .{ .ptr = 0, .len = 0 };
    try std.testing.expectEqual(@as(usize, 0), (try zerde.wasm.bytesFromDescriptor(nothing)).len);
    const failed: zerde.wasm.Slice = .{ .ptr = 0, .len = 5 };
    try std.testing.expectError(error.NullPointer, zerde.wasm.bytesFromDescriptor(failed));
    try std.testing.expectError(error.NullPointer, zerde.wasm.parse(WdPad, allocator, failed));
    try std.testing.expectError(error.NullPointer, zerde.wasm.parseAliased(WdPad, allocator, failed));
    _ = try zerde.wasm.parse(Empty, allocator, nothing);
    _ = try zerde.wasm.parseAliased(Empty, allocator, nothing);
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.wasm.parse(WdPad, allocator, nothing));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.wasm.parseAliased(WdPad, allocator, nothing));
}

test "a wasm serialize that cannot allocate is OutOfMemory" {
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, zerde.wasm.serializeOwned(failing.allocator(), WdPad{ .a = 1, .b = 2 }));
}
const WdPadList = struct { rows: []const WdPad };

test "a resumable wire read allocates a list once, however large, so every item of it is zeroed" {
    const rows = try allocator.alloc(WdPad, 10_000);
    defer allocator.free(rows);
    @memset(rows, .{ .a = 1, .b = 2 });
    var out = try writeCbor(WdPadList{ .rows = rows }, .{}, .{ .deterministic = true });
    defer out.deinit();
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .max_items = 50_003 };
    const sizes = comptime zerde.wire.resumableRegionSizes(WdPadList, wd_serde, cfg);
    const output = try allocator.alignedAlloc(u8, .@"16", sizes.output);
    defer allocator.free(output);
    @memset(output, 0x53);
    var decoder: zerde.wire.Resumable(WdPadList, wd_serde, cfg) = undefined;
    decoder.init(output, @intFromPtr(output.ptr));
    _ = try decoder.feed(out.written());
    const value = (try decoder.finish()).value;
    const memory: zerde.wire.Memory = .{ .base = @intFromPtr(output.ptr), .regions = &.{output} };
    const items = try memory.listOf(zerde.wire.Wire(WdPad), value.rows);
    try std.testing.expectEqual(@as(usize, 10_000), items.len);
    for (items) |*item| try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 2, 0, 0, 0 }, std.mem.asBytes(item));
}

// ---- what a write accepts reads back: nesting, repeated keys, float-zero keys, out of memory --------------------------------

/// `depth` one-element arrays around a 0, in JSON text and in CBOR.
fn jsonArrays(arena: std.mem.Allocator, depth: usize) ![]u8 {
    const out = try arena.alloc(u8, 2 * depth + 1);
    @memset(out[0..depth], '[');
    out[depth] = '0';
    @memset(out[depth + 1 ..], ']');
    return out;
}

fn cborArrays(arena: std.mem.Allocator, depth: usize) ![]u8 {
    const out = try arena.alloc(u8, depth + 1);
    @memset(out[0..depth], 0x81);
    out[depth] = 0x00;
    return out;
}

/// The write of `value` by `serializeWith`, in `arena`, read back whole by the format's own reader.
fn writeAndReadBack(comptime Format: type, arena: std.mem.Allocator, value: anytype, comptime format_cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    try zerde.serializeWith(Format, &out.writer, value, .{}, format_cfg);
    _ = try Format.parseSlice(Format.Raw, arena, out.written());
}

fn writeInFills(comptime Format: type, value: anytype) !void {
    var writer = zerde.resumable.Writer(Format, @TypeOf(value), .{}, .{}).init();
    var window: [4096]u8 = undefined;
    while (!(try writer.fill(value, &window)).done) {}
}

test "a pull reader skip at the end of a container is an error" {
    var json = try zerde.json.pullReader(allocator, "[[],7,8]", .{});
    defer json.deinit();
    _ = try json.next();
    _ = try json.next();
    try std.testing.expectError(error.UnexpectedType, json.skip());

    var cbor = try zerde.cbor.pullReader(allocator, "\x80", .{});
    defer cbor.deinit();
    _ = try cbor.next();
    try std.testing.expectError(error.UnexpectedType, cbor.skip());
}

test "a written Raw nests no deeper than 128 with the containers around it" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Json = struct { r: zerde.json.Raw };
    const Cbor = struct { r: zerde.cbor.Raw };
    const fits_json = Json{ .r = .{ .bytes = try jsonArrays(arena, 127) } };
    const deep_json = Json{ .r = .{ .bytes = try jsonArrays(arena, 128) } };
    const fits_cbor = Cbor{ .r = .{ .bytes = try cborArrays(arena, 127) } };
    const deep_cbor = Cbor{ .r = .{ .bytes = try cborArrays(arena, 128) } };
    var out: std.Io.Writer.Allocating = .init(arena);

    inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
        try writeAndReadBack(zerde.json, arena, fits_json, cfg);
        try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, deep_json, .{}, cfg));
    }
    try zerde.json.serializeCanonical(arena, &out.writer, fits_json, .{}, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, deep_json, .{}, .{}));
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        try writeAndReadBack(zerde.cbor, arena, fits_cbor, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, deep_cbor, .{}, cfg));
    }

    try writeInFills(zerde.json, fits_json);
    try writeInFills(zerde.cbor, fits_cbor);
    try std.testing.expectError(error.JsonNestingTooDeep, writeInFills(zerde.json, deep_json));
    try std.testing.expectError(error.CborNestingTooDeep, writeInFills(zerde.cbor, deep_cbor));

    var skeleton: [256]u8 = undefined;
    var refs: [1]zerde.gather.Ref = undefined;
    _ = try zerde.gather.encode(Cbor, &skeleton, &refs, @intFromPtr(fits_cbor.r.bytes.ptr), 1, fits_cbor, .{}, .{});
    try std.testing.expectError(error.CborNestingTooDeep, zerde.gather.encode(Cbor, &skeleton, &refs, @intFromPtr(deep_cbor.r.bytes.ptr), 1, deep_cbor, .{}, .{}));
}

test "written extras nest no deeper than 128 with the structs around them" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Json = struct {
        inner: struct {
            rest: zerde.json.Raw,
            pub const serde = .{ .extras = "rest" };
        },
    };
    const Cbor = struct {
        inner: struct {
            rest: zerde.cbor.Raw,
            pub const serde = .{ .extras = "rest" };
        },
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    // Two structs are open around the value of the member `x`.
    for ([_]usize{ 126, 127 }) |depth| {
        const json: Json = .{ .inner = .{ .rest = .{ .bytes = try std.mem.concat(arena, u8, &.{ "{\"x\":", try jsonArrays(arena, depth), "}" }) } } };
        const cbor: Cbor = .{ .inner = .{ .rest = .{ .bytes = try std.mem.concat(arena, u8, &.{ "\xa1\x61x", try cborArrays(arena, depth) }) } } };
        if (depth == 126) {
            try writeAndReadBack(zerde.json, arena, json, .{});
            try writeAndReadBack(zerde.json, arena, json, .{ .canonical = true });
            try zerde.json.serializeCanonical(arena, &out.writer, json, .{}, .{});
            try writeAndReadBack(zerde.cbor, arena, cbor, .{});
            try writeAndReadBack(zerde.cbor, arena, cbor, .{ .deterministic = true });
        } else {
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, json, .{}, .{}));
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, json, .{}, .{ .canonical = true }));
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, json, .{}, .{}));
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, cbor, .{}, .{}));
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, cbor, .{}, .{ .deterministic = true }));
        }
    }
}

test "a typed CBOR write refuses the 129th container" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Maps alone, then arrays between the maps.
    const Node = struct {
        next: ?*const @This() = null,
    };
    const Tree = struct { items: []const @This() };
    var linked: Node = .{};
    for (1..128) |_| {
        const next = try arena.create(Node);
        next.* = linked;
        linked = .{ .next = next };
    }
    var tree: Tree = .{ .items = &.{} };
    for (1..64) |_| {
        const items = try arena.alloc(Tree, 1);
        items[0] = tree;
        tree = .{ .items = items };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        try writeAndReadBack(zerde.cbor, arena, linked, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, Node{ .next = &linked }, .{}, cfg));
        try writeAndReadBack(zerde.cbor, arena, tree, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, @as([]const Tree, &.{tree}), .{}, cfg));
    }
}

/// A hook that writes `arrays` one-element arrays around a 0, or around `raw` when it has one.
const HookNest = struct {
    arrays: usize,
    raw: ?[]const u8 = null,

    pub fn zerdeEncode(self: HookNest, encoder: anytype) anyerror!void {
        for (0..self.arrays) |_| try encoder.beginArray(1);
        if (self.raw) |bytes| try encoder.writeRaw(bytes) else try encoder.writeInt(0);
        for (0..self.arrays) |_| try encoder.endArray();
    }
};

test "a hook's containers and Raw count the containers around the hook" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Holder = struct { h: HookNest };
    var out: std.Io.Writer.Allocating = .init(arena);
    // The struct is one container, so the hook has 127 left, its own and its Raw's together.
    const fits_json = [_]Holder{ .{ .h = .{ .arrays = 127 } }, .{ .h = .{ .arrays = 1, .raw = try jsonArrays(arena, 126) } } };
    const deep_json = [_]Holder{ .{ .h = .{ .arrays = 128 } }, .{ .h = .{ .arrays = 1, .raw = try jsonArrays(arena, 127) } } };
    for (fits_json, deep_json) |fits, deep| {
        inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
            try writeAndReadBack(zerde.json, arena, fits, cfg);
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, deep, .{}, cfg));
        }
        try zerde.json.serializeCanonical(arena, &out.writer, fits, .{}, .{});
        try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, deep, .{}, .{}));
    }
    const fits_cbor = [_]Holder{ .{ .h = .{ .arrays = 127 } }, .{ .h = .{ .arrays = 1, .raw = try cborArrays(arena, 126) } } };
    const deep_cbor = [_]Holder{ .{ .h = .{ .arrays = 128 } }, .{ .h = .{ .arrays = 1, .raw = try cborArrays(arena, 127) } } };
    for (fits_cbor, deep_cbor) |fits, deep| {
        inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
            try writeAndReadBack(zerde.cbor, arena, fits, cfg);
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, deep, .{}, cfg));
        }
    }
}

test "a value writer's writeRaw counts the containers the writer has open" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
        var writer = zerde.json.valueWriter(arena, &out.writer, cfg);
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeRaw(try jsonArrays(arena, 127));
        try std.testing.expectError(error.JsonNestingTooDeep, writer.writeRaw(try jsonArrays(arena, 128)));
    }
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        var writer = zerde.cbor.valueWriter(arena, &out.writer, cfg);
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeRaw(try cborArrays(arena, 127));
        try std.testing.expectError(error.CborNestingTooDeep, writer.writeRaw(try cborArrays(arena, 128)));
    }
}

test "an unsorted JSON value writer refuses a repeated key and keeps the order it was given" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{ .sort_keys = false });
    defer writer.deinit();
    try writer.beginMap();
    for ([_][]const u8{ "bb", "c", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try writer.endMap();
    try std.testing.expectEqualStrings("{\"bb\":null,\"c\":null,\"a\":null}", out.written());
    // The two `a` are not neighbours as written.
    try writer.beginMap();
    for ([_][]const u8{ "a", "b", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try std.testing.expectError(error.DuplicateField, writer.endMap());
}

test "a deterministic CBOR write takes no float-zero key a strict read refuses" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const composite = "\x81\xf9\x00\x00";
    {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
        defer writer.deinit();
        try writer.beginMap();
        try writer.writeFloat(0.0);
        try writer.writeInt(1);
        try writer.writeFloat(-0.0);
        try writer.writeInt(2);
        try std.testing.expectError(error.DuplicateField, writer.endMap());
    }
    {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
        defer writer.deinit();
        try writer.beginMap();
        try writer.writeRaw(composite);
        try writer.writeInt(1);
        try std.testing.expectError(error.NonDeterministicEncoding, writer.endMap());
    }
    var serializer = zerde.cbor.serializer(&out.writer, .{ .deterministic = true });
    var encoder = serializer.encoder();
    try encoder.beginMap(2);
    try encoder.writeFloat(0.0);
    try encoder.writeInt(1);
    try std.testing.expectError(error.DuplicateField, encoder.writeFloat(-0.0));
    encoder = serializer.encoder();
    try encoder.beginMap(1);
    try std.testing.expectError(error.NonDeterministicEncoding, encoder.writeRaw(composite));

    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.canonicalize(allocator, "\xa1" ++ composite ++ "\x01"));
    // One map, one zero of either sign: a key like any other.
    const one = try zerde.cbor.canonicalize(allocator, "\xa1\xf9\x80\x00\x01");
    defer allocator.free(one);
    try zerde.cbor.verifyStrict(one, true);
}

test "canonicalizeInto takes a scratch too small to align" {
    var backing: [8]u8 align(4) = undefined;
    var dst: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\x01", try zerde.cbor.canonicalizeInto(&dst, backing[1..2], "\x01"));
    try std.testing.expectError(error.OutOfMemory, zerde.cbor.canonicalizeInto(&dst, backing[1..2], "\xa1\x01\x02"));
}

test "CBOR writes refuse an integer below what the head holds" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    try std.testing.expectError(error.CborIntegerOutOfRange, writer.writeInt(std.math.minInt(i128)));
    try writer.writeInt(-(1 << 64));
    try std.testing.expectEqualStrings("\x3b\xff\xff\xff\xff\xff\xff\xff\xff", out.written());
}

fn canonicalizeAndFree(gpa: std.mem.Allocator, text: []const u8) !void {
    gpa.free(try zerde.json.canonicalize(gpa, text));
}

fn readExtrasAndFree(gpa: std.mem.Allocator, text: []const u8) !void {
    const Value = struct {
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const value = try zerde.parseSlice(zerde.json, Value, gpa, text);
    zerde.free(gpa, value);
}

test "a JSON write into its own memory reports that it ran out as OutOfMemory" {
    const text = "{\"a\":[{\"b\":\"" ++ &@as([300]u8, @splat('x')) ++ "\"}],\"c\":1.5}";
    try std.testing.checkAllAllocationFailures(moving_allocator, canonicalizeAndFree, .{@as([]const u8, text)});
    try std.testing.checkAllAllocationFailures(moving_allocator, readExtrasAndFree, .{@as([]const u8, text)});
}

test "a JSON write refuses a Raw closed by the wrong bracket" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    for ([_][]const u8{ "[1}", "{\"a\":1]", "[{\"a\":[]]]" }) |text| {
        try std.testing.expectError(error.UnexpectedToken, writer.writeRaw(text));
    }
    try std.testing.expectEqualStrings("", out.written());
}

fn writeHookMap(gpa: std.mem.Allocator) !void {
    const Map = struct {
        pub fn zerdeEncode(_: @This(), encoder: anytype) anyerror!void {
            try encoder.beginMap(1);
            try encoder.writeText("k");
            try encoder.beginArray(1);
            try encoder.writeText(&@as([300]u8, @splat('x')));
            try encoder.endArray();
            try encoder.endMap();
        }
    };
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try zerde.json.serializeCanonical(gpa, &out, Map{}, .{}, .{});
}

fn writeValues(comptime Format: type, gpa: std.mem.Allocator) !void {
    var buffer: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var writer = Format.valueWriter(gpa, &out, .{});
    defer writer.deinit();
    const text: [300]u8 = @splat('x');
    try writer.beginArray();
    try writer.beginMap();
    for ([_][]const u8{ "a", "b", "c" }) |key| {
        try writer.writeText(key);
        try writer.beginArray();
        try writer.writeNull();
        try writer.writeBool(true);
        try writer.writeInt(1 << 40);
        try writer.writeFloat(1.5);
        try writer.writeText(&text);
        try writer.writeBytes(&text);
        try writer.writeRaw(if (Format == zerde.cbor) "\x81\x00" else "[0]");
        try writer.endArray();
    }
    try writer.endMap();
    try writer.endArray();
    try writer.finish();
}

test "a value writer that cannot grow its buffers reports OutOfMemory" {
    try std.testing.checkAllAllocationFailures(moving_allocator, writeHookMap, .{});
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const Write = struct {
            fn run(gpa: std.mem.Allocator) !void {
                try writeValues(Format, gpa);
            }
        };
        try std.testing.checkAllAllocationFailures(moving_allocator, Write.run, .{});
    }
}

test "a CBOR value writer refuses a repeated key in any spelling when it keeps the order" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_][2][]const u8{ .{ "\x61a", "\x61a" }, .{ "\x61a", "\x78\x01a" }, .{ "\x81\x01", "\x9f\x01\xff" } }) |keys| {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{});
        defer writer.deinit();
        try writer.beginMap();
        for (keys) |key| {
            try writer.writeRaw(key);
            try writer.writeNull();
        }
        try std.testing.expectError(error.DuplicateField, writer.endMap());
    }
    var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer writer.deinit();
    try writer.beginMap();
    for ([_][]const u8{ "\xff", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try writer.endMap();
    try std.testing.expectEqualStrings("\xa2\x61\xff\xf6\x61a\xf6", out.written());
}

test "a CBOR write refuses extras that a read would not take back" {
    const Value = struct {
        b: u8 = 1,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.UnexpectedType, "\xa1\x01\x02" },
        .{ error.UnexpectedType, "\xa1\x41b\x02" },
        .{ error.UnexpectedType, "\xa1\xd9\xd9\xf7\x61b\x02" },
        .{ error.NonDeterministicEncoding, "\xa1\x78\x01b\x02" },
        .{ error.NonDeterministicEncoding, "\xa1\x7f\x61b\xff\x02" },
    };
    for (cases) |case| {
        try std.testing.expectError(case[0], zerde.serializeWith(zerde.cbor, &out.writer, Value{ .rest = .{ .bytes = case[1] } }, .{}, .{}));
    }
    // Merged in key order, `b` out of place would pass the declared `b` and be written beside it.
    const Merged = struct {
        a: u8 = 1,
        c: u8 = 1,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest", .field_order = .encoded_key };
    };
    const unsorted: Merged = .{ .rest = .{ .bytes = "\xa2\x61b\x02\x61a\x02" } };
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, unsorted, .{}, .{}));
}

// ---- TOML and YAML documents ------------------------------------------------------------------------------

/// The document that `input` holds, as the compact JSON of its dynamic value.
fn expectDocument(comptime Format: type, input: []const u8, json: []const u8) !void {
    var value = zerde.value.parseSlice(Format, allocator, input) catch |err| {
        std.debug.print("refused with {s}: {f}\n", .{ @errorName(err), std.zig.fmtString(input) });
        return err;
    };
    defer value.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serialize(zerde.json, &out.writer, value);
    try std.testing.expectEqualStrings(json, out.written());
}

fn expectDocumentError(comptime Format: type, expected: anyerror, input: []const u8) !void {
    var value = zerde.value.parseSlice(Format, allocator, input) catch |err| {
        if (err != expected) std.debug.print("{s} for: {f}\n", .{ @errorName(err), std.zig.fmtString(input) });
        return std.testing.expectEqual(expected, err);
    };
    value.deinit(allocator);
    std.debug.print("accepted: {f}\n", .{std.zig.fmtString(input)});
    return error.TestExpectedError;
}

test "YAML reads its subset as YAML 1.2 does" {
    const cases = [_][2][]const u8{
        .{ "a:\n- 1\n- 2\nb: 3\n", "{\"a\":[1,2],\"b\":3}" },
        .{ "a:\n- 1\n- 2\nadmin_only: true\n", "{\"a\":[1,2],\"admin_only\":true}" },
        .{ "- a:\n  - 1\n  b: 2\n", "[{\"a\":[1],\"b\":2}]" },
        .{ "- a:\n    b: 2\n", "[{\"a\":{\"b\":2}}]" },
        .{ "- a:\n  b: 2\n", "[{\"a\":null,\"b\":2}]" },
        .{ "k:\n- x:\n- y\n", "{\"k\":[{\"x\":null},\"y\"]}" },
        .{ "a: 1 # c\n", "{\"a\":1}" },
        .{ "a: b#c\n", "{\"a\":\"b#c\"}" },
        .{ "a: # c\n  b: 1\n", "{\"a\":{\"b\":1}}" },
        .{ "a: \"x\" # c\n", "{\"a\":\"x\"}" },
        .{ "a: [1] # c\n", "{\"a\":[1]}" },
        .{ "- # c\n- 1 # c\n", "[null,1]" },
        .{ "a # b: c\n", "\"a\"" },
        .{ "- - 1\n  - 2\n- 3\n", "[[1,2],3]" },
        .{ "-\t- 1\n", "[[1]]" },
        .{ "-\n  a: 1\n", "[{\"a\":1}]" },
        .{ "a: {}\n", "{\"a\":{}}" },
        .{ "- {}\n", "[{}]" },
        .{ "a: [{}, [], [1,], [[2], 'x, y', \"]\"]]\n", "{\"a\":[{},[],[1],[[2],\"x, y\",\"]\"]]}" },
        .{ "a: [a:b, c#d]\n", "{\"a\":[\"a:b\",\"c#d\"]}" },
        .{ "a:\n  -\t1\n", "{\"a\":[1]}" },
        .{ "a:\t1\n", "{\"a\":1}" },
        .{ "a : 1\n\"b\" : 2\n", "{\"a\":1,\"b\":2}" },
        .{ "\"a:b\": 'c: d'\n", "{\"a:b\":\"c: d\"}" },
        .{ "a: it's\n", "{\"a\":\"it's\"}" },
        .{ "a: 'it''s'\nb: ''''\nc: ''\n", "{\"a\":\"it's\",\"b\":\"'\",\"c\":\"\"}" },
        .{ "a: x:y\n", "{\"a\":\"x:y\"}" },
        .{ "a:x\n", "\"a:x\"" },
        .{ "...abc\n", "\"...abc\"" },
        .{ "---abc\n", "\"---abc\"" },
        .{ "?a: -b\nc: :d\n", "{\"?a\":\"-b\",\"c\":\":d\"}" },
        .{ "a: Null\nb: NULL\nc: ~\nd:\n", "{\"a\":null,\"b\":null,\"c\":null,\"d\":null}" },
        .{ "a: True\nb: FALSE\nc: tRue\n", "{\"a\":true,\"b\":false,\"c\":\"tRue\"}" },
        .{ "country: no\nenabled: yes\n", "{\"country\":\"no\",\"enabled\":\"yes\"}" },
        .{ "\xef\xbb\xbfb: 3\n", "{\"b\":3}" },
        .{ "a: 1\rb: 2\r\nc: 3", "{\"a\":1,\"b\":2,\"c\":3}" },
        .{ "---\na: 1\n...\n# end\n", "{\"a\":1}" },
        .{ "# start\n--- # document\na: 1\n... # end\n", "{\"a\":1}" },
        .{ "---\t# c\n...\t# c\n", "null" },
        .{ "  ---\n", "\"---\"" },
        .{ "a: \"\\0\\a\\b\\t\\n\\v\\f\\r\\e\\\"\\/\\\\\\ \\\t\"\n", "{\"a\":\"\\u0000\\u0007\\b\\t\\n\\u000b\\f\\r\\u001b\\\"/\\\\ \\t\"}" },
        .{ "a: \"\\N\\_\\L\\P\\x41\\xe9\\u20AC\\U0001F600\"\n", "{\"a\":\"\u{85}\u{a0}\u{2028}\u{2029}A\u{e9}\u{20ac}\u{1f600}\"}" },
    };
    for (cases) |case| try expectDocument(zerde.yaml, case[0], case[1]);
}

test "a YAML bool word is text that a bool field reads" {
    const Doc = struct { country: []const u8, enabled: bool, quiet: ?bool, mode: enum { on, off } };
    const doc = try zerde.parseSlice(zerde.yaml, Doc, allocator, "country: no\nenabled: Yes\nquiet: n\nmode: off\n");
    defer zerde.free(allocator, doc);
    try std.testing.expectEqualStrings("no", doc.country);
    try std.testing.expectEqual(true, doc.enabled);
    try std.testing.expectEqual(@as(?bool, false), doc.quiet);
    try std.testing.expectEqual(.off, doc.mode);
    for ([_][]const u8{ "y", "Y", "yes", "on", "ON" }) |word| {
        var source: [16]u8 = undefined;
        const input = try std.fmt.bufPrint(&source, "a: {s}\n", .{word});
        try std.testing.expectEqual(true, (try zerde.parseSlice(zerde.yaml, struct { a: bool }, allocator, input)).a);
    }
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, struct { a: bool }, allocator, "a: 'yes'\n"));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, struct { a: u8 }, allocator, "a: yes\n"));
}

test "YAML refuses what its subset does not have" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        // Anchors, aliases, tags, block scalars, flow mappings, complex keys, reserved indicators.
        .{ error.UnsupportedYamlFeature, "a: &x 1\n" },
        .{ error.UnsupportedYamlFeature, "b: *x\n" },
        .{ error.UnsupportedYamlFeature, "a: !!str 1\n" },
        .{ error.UnsupportedYamlFeature, "a: |\n  x\n" },
        .{ error.UnsupportedYamlFeature, "a: >-\n  x\n" },
        .{ error.UnsupportedYamlFeature, "a: %x\n" },
        .{ error.UnsupportedYamlFeature, "a: @x\n" },
        .{ error.UnsupportedYamlFeature, "a: `x\n" },
        .{ error.UnsupportedYamlFeature, "a: {b: 1}\n" },
        .{ error.UnsupportedYamlFeature, "a: { }\n" },
        .{ error.UnsupportedYamlFeature, "{\"a\": 1}\n" },
        .{ error.UnsupportedYamlFeature, "&x a: 1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n*x : 2\n" },
        .{ error.UnsupportedYamlFeature, "- &x 1\n" },
        .{ error.UnsupportedYamlFeature, "a: [*x]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b: 1]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b:]\n" },
        .{ error.UnsupportedYamlFeature, "a: [\"b\": 1]\n" },
        .{ error.UnsupportedYamlFeature, "a: [?]\n" },
        .{ error.UnsupportedYamlFeature, "a: [?, b]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b, ?[c]]\n" },
        .{ error.UnsupportedYamlFeature, "a: [:]\n" },
        .{ error.UnsupportedYamlFeature, "a: [{b: 1}]\n" },
        .{ error.UnsupportedYamlFeature, "? a\n: b\n" },
        .{ error.UnsupportedYamlFeature, "?\ta\n" },
        .{ error.UnsupportedYamlFeature, "?\n  a\n" },
        // Directives and more than one document.
        .{ error.UnsupportedYamlFeature, "%YAML 1.2\n---\na: 1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n---\nb: 2\n" },
        .{ error.UnsupportedYamlFeature, "---\n---\n" },
        .{ error.UnsupportedYamlFeature, "--- 1\n" },
        .{ error.UnsupportedYamlFeature, "---\t1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n---\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n...\nb: 2\n" },
        .{ error.UnsupportedYamlFeature, "[1]\n%x\n" },
        .{ error.UnsupportedYamlFeature, "... x\n" },
        .{ error.UnsupportedYamlFeature, "...\tx\n" },
        .{ error.UnsupportedYamlFeature, "...\n---\n" },
        // Lines that no node takes, which includes a scalar over two lines.
        .{ error.InvalidYamlIndentation, "a: x\n- 1\nb: 3\n" },
        .{ error.InvalidYamlIndentation, "  b: 1\na: x\n" },
        .{ error.InvalidYamlIndentation, "a: 1\n b: 2\n" },
        .{ error.InvalidYamlIndentation, "a: one\n  two\n" },
        .{ error.InvalidYamlIndentation, "- a\n  b\n" },
        .{ error.InvalidYamlIndentation, "a: 1\nb\n" },
        .{ error.InvalidYamlIndentation, "[1]\n[2]\n" },
        .{ error.InvalidYamlIndentation, "a: 1\n\tb: 2\n" },
        // What follows a value, and what a value may not start with.
        .{ error.UnexpectedToken, "a: \"x\" y\n" },
        .{ error.UnexpectedToken, "a: \"x\"#c\n" },
        .{ error.UnexpectedToken, "a: [1] x\n" },
        .{ error.UnexpectedToken, "a: {} x\n" },
        .{ error.UnexpectedToken, "\"a\":1\n" },
        .{ error.UnexpectedToken, "[a]: 1\n" },
        .{ error.UnexpectedToken, "a: b: c\n" },
        .{ error.UnexpectedToken, "a: b:\n" },
        .{ error.UnexpectedToken, "a: : b\n" },
        .{ error.UnexpectedToken, "a: }\n" },
        .{ error.UnexpectedToken, "a: ]\n" },
        .{ error.UnexpectedToken, "a: ,x\n" },
        .{ error.UnexpectedToken, "}\n" },
        .{ error.UnexpectedToken, "a: - 1\n" },
        .{ error.UnexpectedToken, "a: -\t1\n" },
        .{ error.UnexpectedToken, "a: -\n" },
        .{ error.UnexpectedToken, "a: [- 1]\n" },
        .{ error.UnexpectedToken, "a: [-]\n" },
        .{ error.UnexpectedToken, "a: [-, b]\n" },
        .{ error.UnexpectedToken, "a: [[b, -]]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1,,2]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [,]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1, # c\n" },
        .{ error.InvalidYamlFlowSequence, "a: [\"x\" y]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [x #c]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [b[c]]\n" },
        .{ error.ExpectedMappingKey, ": 1\n" },
        .{ error.ExpectedMappingKey, "a: 1\n: 2\n" },
        .{ error.InvalidYamlString, "a: \"x\n" },
        .{ error.InvalidYamlString, "a: 'x''\n" },
        .{ error.InvalidYamlEscape, "a: \"\\q\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\x4\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\ud800\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\U00110000\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\U00200041\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\UFFFFFFFF\"\n" },
        .{ error.InvalidYamlEscape, "a: \"x\\\n" },
        .{ error.DuplicateField, "a: 1\n\"a\": 2\n" },
        .{ error.DuplicateField, "\"a\\n\": 1\n\"a\\n\": 2\n" },
        .{ error.InvalidYamlCharacter, "a: \x00\n" },
        .{ error.InvalidYamlCharacter, "a: \x7f\n" },
        // Far enough into the input for the vector scan, and at every offset of it.
        .{ error.InvalidYamlCharacter, "a: " ++ @as([200]u8, @splat('x')) ++ "\x7f" ++ @as([200]u8, @splat('x')) ++ "\n" },
        .{ error.InvalidYamlCharacter, "a: " ++ @as([300]u8, @splat('x')) ++ "\x00" },
        .{ error.InvalidYamlCharacter, "# \x0c\n" },
        .{ error.InvalidUtf8, "a: \xff\n" },
        .{ error.InvalidUtf8, "# \xc0\xaf\n" },
    };
    for (cases) |case| try expectDocumentError(zerde.yaml, case[0], case[1]);
}

test "TOML refuses control characters, a lone CR and tables defined twice" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.InvalidStringCharacter, "a = \"\x00\"\n" },
        .{ error.InvalidStringCharacter, "a = \"\x7f\"\n" },
        .{ error.InvalidStringCharacter, "a = \"\\n\x1f\"\n" },
        .{ error.InvalidStringCharacter, "a = \"x\ny\"\n" },
        .{ error.InvalidStringCharacter, "# \x00\na = 1\n" },
        .{ error.InvalidStringCharacter, "a = 1 # \x7f\n" },
        .{ error.InvalidStringCharacter, "a = [ # \x0b\n]\n" },
        .{ error.UnexpectedToken, "a = 1\rb = 2\n" },
        .{ error.UnexpectedToken, "# c\ra = 1\n" },
        .{ error.UnexpectedToken, "a = [1,\r2]\n" },
        .{ error.InvalidUtf8, "a = \"\xff\"\n" },
        .{ error.DuplicateField, "a.b = 1\n[a]\n" },
        .{ error.DuplicateField, "[a.b]\n[a]\nb.c = 1\n" },
        .{ error.DuplicateField, "[a.b.c]\nz = 9\n[a]\nb.c.t = 1\n" },
        .{ error.DuplicateField, "[a]\n[a]\n" },
        .{ error.DuplicateField, "[a.b]\n[a]\n[a]\n" },
        .{ error.DuplicateField, "[[a]]\n[x]\n[[x.y]]\n[x]\n" },
        .{ error.DuplicateField, "[x]\n[[x.y]]\n[z]\n[x.y.q]\n[x]\n" },
        .{ error.DuplicateField, "[[x.y]]\n[x]\ny.q = 1\n" },
        .{ error.DuplicateField, "\"a\\n\" = 1\n\"a\\n\" = 2\n" },
        .{ error.DuplicateField, "a = 1\na = 2\n" },
        .{ error.UnexpectedType, "a = 1\n[a]\n" },
        .{ error.UnexpectedType, "[[a]]\n[a]\n" },
        .{ error.UnexpectedType, "a = 1\na.b = 2\n" },
        .{ error.UnexpectedEndOfInput, "a = [[\"b\"]" },
        .{ error.UnexpectedEndOfInput, "a = [[1]" },
        .{ error.UnexpectedEndOfInput, "a = [\"\\n\"" },
        .{ error.UnexpectedToken, "a = [[\"x\"] x" },
    };
    for (cases) |case| try expectDocumentError(zerde.toml, case[0], case[1]);
}

test "TOML reads tables as TOML 1.0 defines them" {
    const cases = [_][2][]const u8{
        // A header may name the parent of a table that has one already, once.
        .{ "[a.b]\nx = 1\n[a]\ny = 2\n", "{\"a\":{\"b\":{\"x\":1},\"y\":2}}" },
        // Dotted keys extend their own tables, and a header may add a table below one.
        .{ "a.b = 1\na.c = 2\n[a.d]\ne = 3\n", "{\"a\":{\"b\":1,\"c\":2,\"d\":{\"e\":3}}}" },
        .{ "[[t]]\na.b = 1\n[[t]]\na.b = 2\n[t.u]\n", "{\"t\":[{\"a\":{\"b\":1}},{\"a\":{\"b\":2},\"u\":{}}]}" },
        .{ "a = \"\t\" # \t\r\nb = [\r\n 1, # c\r\n]\r\n", "{\"a\":\"\\t\",\"b\":[1]}" },
    };
    for (cases) |case| try expectDocument(zerde.toml, case[0], case[1]);
}

fn expectNestingBound(comptime Format: type, comptime too_deep: anyerror, open: []const u8, close: []const u8, head: []const u8) !void {
    const Sample = struct {
        fn text(levels: usize, o: []const u8, c: []const u8, h: []const u8) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, h);
            for (0..levels) |_| try out.appendSlice(allocator, o);
            for (0..levels) |_| try out.appendSlice(allocator, c);
            try out.append(allocator, '\n');
            return out.toOwnedSlice(allocator);
        }
    };
    // 128 containers with the root table or mapping.
    const fits = try Sample.text(127, open, close, head);
    defer allocator.free(fits);
    var value = try zerde.value.parseSlice(Format, allocator, fits);
    value.deinit(allocator);
    for ([_]usize{ 128, 200_000 }) |levels| {
        const deep = try Sample.text(levels, open, close, head);
        defer allocator.free(deep);
        try expectDocumentError(Format, too_deep, deep);
    }
}

test "TOML and YAML refuse more than 128 open containers" {
    // TOML counts its arrays in the parser; the root table is one more container of the read.
    try expectDocumentError(zerde.toml, error.TomlNestingTooDeep, "a = " ++ @as([129]u8, @splat('[')) ++ @as([129]u8, @splat(']')));
    try expectNestingBound(zerde.toml, error.TomlNestingTooDeep, "[", "]", "a = ");
    try expectNestingBound(zerde.yaml, error.YamlNestingTooDeep, "[", "]", "a: ");
    try expectNestingBound(zerde.yaml, error.YamlNestingTooDeep, "- ", "", "a:\n");
    // A parse that stops in the document, not in the read: every level a block of its own.
    var blocks: std.ArrayList(u8) = .empty;
    defer blocks.deinit(allocator);
    for (0..129) |level| {
        for (0..level) |_| try blocks.append(allocator, ' ');
        try blocks.appendSlice(allocator, "a:\n");
    }
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.YamlNestingTooDeep, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, blocks.items, &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.location.offset != null);
}

test "a TOML dotted key of 200,000 parts parses and is freed" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..200_000) |_| try input.appendSlice(allocator, "a.");
    try input.appendSlice(allocator, "a = 1\nb = 2\n");
    const doc = try zerde.parseSlice(zerde.toml, struct { b: u8 }, allocator, input.items);
    try std.testing.expectEqual(@as(u8, 2), doc.b);
}

test "TOML and YAML tables of 80,000 keys find a repeated key and take under a second" {
    const count = 80_000;
    const order = try allocator.alloc(u32, count);
    defer allocator.free(order);
    var prng = std.Random.DefaultPrng.init(7);
    for (0..3) |direction| {
        for (order, 0..) |*slot, i| slot.* = @intCast(if (direction == 1) count - 1 - i else i);
        if (direction == 2) prng.random().shuffle(u32, order);
        inline for (.{ zerde.toml, zerde.yaml }) |Format| {
            var input: std.Io.Writer.Allocating = .init(allocator);
            defer input.deinit();
            for (order) |key| try input.writer.print("k{d:0>6}{s}{d}\n", .{ key, if (Format == zerde.toml) " = " else ": ", key });
            const started = std.Io.Clock.awake.now(std.testing.io);
            const doc = try zerde.parseSlice(Format, struct { k000000: u32, k079999: u32 }, allocator, input.written());
            const elapsed = started.durationTo(std.Io.Clock.awake.now(std.testing.io));
            try std.testing.expectEqual(@as(u32, 0), doc.k000000);
            try std.testing.expectEqual(@as(u32, count - 1), doc.k079999);
            if (@import("builtin").mode == .fast) try std.testing.expect(elapsed.toMilliseconds() < 1000);
            // A repeat of the first, a middle and the last key.
            for ([_]u32{ order[0], order[count / 3], order[count - 1] }) |key| {
                const end = input.written().len;
                try input.writer.print("k{d:0>6}{s}0\n", .{ key, if (Format == zerde.toml) " = " else ": " });
                try std.testing.expectError(error.DuplicateField, zerde.parseSlice(Format, struct {}, allocator, input.written()));
                input.shrinkRetainingCapacity(end);
            }
        }
    }
}

test "a table of TOML keys finds every repeated key across its index runs" {
    // Each size up to 70 spans another set of sorted runs; the keys go in out of order.
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    for (0..70) |n| {
        const key = (n * 37) % 70;
        try input.writer.print("k{d} = 1\n", .{key});
        const end = input.written().len;
        for (0..n + 1) |earlier| {
            try input.writer.print("k{d} = 1\n", .{(earlier * 37) % 70});
            try std.testing.expectError(error.DuplicateField, zerde.parseSlice(zerde.toml, struct {}, allocator, input.written()));
            input.shrinkRetainingCapacity(end);
        }
        _ = try zerde.parseSlice(zerde.toml, struct {}, allocator, input.written());
    }
}

fn DocumentEverywhere(comptime Format: type) type {
    return struct {
        fn parse(gpa: std.mem.Allocator, input: []const u8) !void {
            var value = try zerde.value.parseSlice(Format, gpa, input);
            value.deinit(gpa);
            var reader = std.Io.Reader.fixed(input);
            var from_reader = try zerde.value.deserialize(Format, gpa, &reader);
            from_reader.deinit(gpa);
        }
    };
}

test "TOML and YAML documents are freed after a failed allocation" {
    const toml = "\"a\\n\" = \"b\\t\"\nc.d = [[\"e\\n\"], [1]]\n[f.g]\nh = 1\n[[i]]\nj = \"\\u00e9\"\n[[i]]\nk0 = 0\nk1 = 1\nk2 = 2\nk3 = 3\nk4 = 4\nk5 = 5\nk6 = 6\nk7 = 7\nk8 = 8\nk9 = 9\nka = 1\nkb = 2\nkc = 3\nkd = 4\nke = 5\nkf = 6\nkg = 7\n";
    const yaml = "\"a\\n\": \"b\\t\"\nc:\n  d: [[\"e\\n\"], [1]]\n  f:\n  - g: 'h''i'\n    j: {}\n  - - 1\nk0: 0\nk1: 1\nk2: 2\nk3: 3\nk4: 4\nk5: 5\nk6: 6\nk7: 7\nk8: 8\nk9: 9\nka: 1\nkb: 2\nkc: 3\nkd: 4\nke: 5\n";
    try std.testing.checkAllAllocationFailures(moving_allocator, DocumentEverywhere(zerde.toml).parse, .{@as([]const u8, toml)});
    try std.testing.checkAllAllocationFailures(moving_allocator, DocumentEverywhere(zerde.yaml).parse, .{@as([]const u8, yaml)});
}

/// What `value` reads back as from the text that `Format` writes for it.
fn expectWritesBack(comptime Format: type, comptime T: type, value: T, comptime format_cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(Format, &out.writer, value, .{}, format_cfg);
    const back = zerde.parseSlice(Format, T, allocator, out.written()) catch |err| {
        std.debug.print("{s} for: {f}\n", .{ @errorName(err), std.zig.fmtString(out.written()) });
        return err;
    };
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(value, back);
}

test "YAML writes nested mappings and sequences in columns it reads back" {
    const Inner = struct { x: u8, z: ?u8 = null };
    const Empty = struct {};
    const Item = struct { inner: Inner, y: u8 };
    const Doc = struct {
        items: []const Item,
        optional: []const struct { inner: ?Inner, after: ?Inner },
        nested: []const []const Item,
        empty: Empty,
        empties: []const Empty,
        holder: []const struct { e: Empty, f: ?Empty, l: []const u8 },
        deep: struct { a: struct { b: []const []const []const u8 } },
        lists: []const []const []const Inner,
        bytes: []const zerde.ByteString,
        one: zerde.ByteString,
    };
    const item: Item = .{ .inner = .{ .x = 1 }, .y = 2 };
    const value: Doc = .{
        .items = &.{ item, .{ .inner = .{ .x = 3, .z = 4 }, .y = 5 } },
        .optional = &.{ .{ .inner = .{ .x = 1 }, .after = null }, .{ .inner = null, .after = .{ .x = 2 } } },
        .nested = &.{ &.{ item, item }, &.{}, &.{item} },
        .empty = .{},
        .empties = &.{ .{}, .{} },
        .holder = &.{.{ .e = .{}, .f = .{}, .l = "v" }},
        .deep = .{ .a = .{ .b = &.{ &.{ "a", "b" }, &.{} } } },
        .lists = &.{&.{&.{.{ .x = 7 }}}},
        .bytes = &.{ .{ .bytes = "ab" }, .{ .bytes = "" } },
        .one = .{ .bytes = "c d" },
    };
    inline for (.{ 0, 1, 2, 4, 40 }) |width| {
        try expectWritesBack(zerde.yaml, Doc, value, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const Item, value.items, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const ?Item, &.{ item, null }, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const []const u8, &.{ "a", "", "- b" }, .{ .indent_width = width });
    }
    try expectWritesBack(zerde.yaml, Empty, .{}, .{});

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Columns = struct { l: []const Item, e: Empty, y: []const u8 };
    try zerde.serializeWith(zerde.yaml, &out.writer, Columns{ .l = &.{item}, .e = .{}, .y = "no" }, .{}, .{ .indent_width = 4 });
    try std.testing.expectEqualStrings(
        \\l:
        \\    -   inner:
        \\            x: 1
        \\            z: null
        \\        "y": 2
        \\e: {}
        \\"y": "no"
    , out.written());
}

test "TOML writes an optional list of structs and bytes as it reads them" {
    const Row = struct { x: u8 };
    const Doc = struct {
        t: ?[]const Row,
        u: ?*const []const Row,
        nested: struct { t: ?[2]Row },
        bytes: []const zerde.ByteString,
        one: zerde.ByteString,
        maybe: ?zerde.ByteString,
    };
    const rows: []const Row = &.{.{ .x = 1 }};
    try expectWritesBack(zerde.toml, Doc, .{
        .t = rows,
        .u = &rows,
        .nested = .{ .t = .{ .{ .x = 2 }, .{ .x = 3 } } },
        .bytes = &.{ .{ .bytes = "ab" }, .{ .bytes = "\x7f" } },
        .one = .{ .bytes = "c" },
        .maybe = .{ .bytes = "d" },
    }, .{});
}

test "a YAML string that reads as something else is written quoted" {
    for ([_][]const u8{ "\u{FEFF}abc", "...", "... abc", "...abc", "--- abc", " lead", " 1", " true", "''", "\"x\"", "!x", "&x", "*x", "|", ">", "%x", "@x", "`x", "=", "<<", "yes", "N", "off", "Null", "a\u{85}b", "a\u{9f}", "\u{2028}", "\u{2029}", "\x00\x01\x08\x7f" }) |text| {
        const Doc = struct { v: []const u8 };
        try expectWritesBack(zerde.yaml, Doc, .{ .v = text }, .{});
        try expectWritesBack(zerde.yaml, []const u8, text, .{});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, text);
        // `...abc` is plain text to every parser; the others only mean themselves quoted.
        if (!std.mem.eql(u8, text, "...abc")) try std.testing.expectEqual('"', out.written()[0]);
    }
}

/// Pieces of text that a writer must quote or escape, or that a reader could take for something else.
const hostile_fragments = [_][]const u8{
    "",     " ",    "  ",  "\t", "\n", "\r",  "\"",   "'",   "''", "\\",   "- ",   "-",    "? ",     ": ",       ":",        " #",     "#",
    "&",    "*",    "!",   "|",  ">",  "%",   "@",    "`",   "=",  "{",    "}",    "[",    "]",      ",",        "...",      "---",    "~",
    "null", "true", "yes", "on", "1",  "0x1", ".inf", "1e5", "a",  "\x00", "\x1b", "\x7f", "\u{85}", "\u{2028}", "\u{feff}", "\u{e9}",
};

test "hostile strings round-trip as TOML and YAML values and keys" {
    for (hostile_fragments) |first| {
        for (hostile_fragments) |second| {
            const text = try std.mem.concat(allocator, u8, &.{ first, second });
            defer allocator.free(text);
            const Doc = struct { v: []const u8, l: []const []const u8 };
            const doc: Doc = .{ .v = text, .l = &.{ text, text } };
            try expectWritesBack(zerde.toml, Doc, doc, .{});
            try expectWritesBack(zerde.yaml, Doc, doc, .{});
            try expectWritesBack(zerde.yaml, []const u8, text, .{});

            inline for (.{ zerde.toml, zerde.yaml }) |Format| {
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try Format.writeKey(&out.writer, text);
                try out.writer.writeAll(if (Format == zerde.toml) " = 1\n" else ": 1\n");
                var value = zerde.value.parseSlice(Format, allocator, out.written()) catch |err| {
                    std.debug.print("{s} for key: {f}\n", .{ @errorName(err), std.zig.fmtString(out.written()) });
                    return err;
                };
                defer value.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 1), value.object.len);
                try std.testing.expectEqualStrings(text, value.object[0].key.bytes);
            }
        }
    }
}

test "TOML and YAML refuse text that is not UTF-8, read and written" {
    const bad = "a\xffb";
    const Doc = struct { a: []const u8 };
    for ([_][]const u8{ "a = \"" ++ bad ++ "\"", "a = [\"" ++ bad ++ "\"]", "\"" ++ bad ++ "\" = 1", "a = \"x\"\nskipped = \"" ++ bad ++ "\"", "a = \"x\"\n\"" ++ bad ++ "\" = 1" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.toml, Doc, allocator, input));
    }
    for ([_][]const u8{ "a: " ++ bad, "a: [" ++ bad ++ "]", bad ++ ": 1", "a: x\nskipped: \"" ++ bad ++ "\"", "a: x\n" ++ bad ++ ": 1" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.yaml, Doc, allocator, input));
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ zerde.toml, zerde.yaml }) |Format| {
        // A field, lists of strings, quoted and plain, and a key.
        for ([_][]const u8{ bad, "- " ++ bad }) |text| {
            try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, Doc{ .a = text }));
            try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { l: []const []const u8 }{ .l = &.{ "ok", text } }));
            try std.testing.expectError(error.InvalidUtf8, Format.writeKey(&out.writer, text));
        }
        // A TOML or YAML document holds text only, so a byte array and a byte string are checked as text.
        try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { b: [2]u8 }{ .b = .{ 0xff, 0 } }));
        try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { b: zerde.ByteString }{ .b = .{ .bytes = "\xff\x00" } }));
    }
    try std.testing.expectError(error.InvalidUtf8, zerde.serialize(zerde.yaml, &out.writer, @as([]const u8, bad)));
}

/// A recursive value of `n` nested lists, each a mapping and a sequence, and at the bottom a list of numbers.
const Chain = struct { v: u8 = 1, l: ?[]const Chain = null, e: ?[]const u16 = null, deeper: ?[]const []const u16 = null };

fn chain(arena: std.mem.Allocator, lists: usize, bottom: Chain) !Chain {
    var value = bottom;
    for (0..lists) |_| value = .{ .l = try arena.dupe(Chain, &.{value}) };
    return value;
}

test "the TOML and YAML writers take as many open containers as their readers" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The root, 63 lists of one mapping each and one list of numbers are 128 containers; a list in a list is 129.
    const fits = try chain(arena, 63, .{ .e = &.{1} });
    const too_deep = [_]Chain{
        try chain(arena, 63, .{ .deeper = &.{&.{1}} }),
        try chain(arena, 64, .{}),
        try chain(arena, 200, .{}),
    };
    inline for (.{ zerde.toml, zerde.yaml }, .{ error.TomlNestingTooDeep, error.YamlNestingTooDeep }) |Format, err| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, fits, .{ .omit_null_fields = true }, .{});
        _ = try zerde.parseSlice(Format, Chain, arena, out.written());
        for (too_deep) |value| {
            out.clearRetainingCapacity();
            try std.testing.expectError(err, zerde.serializeWith(Format, &out.writer, value, .{ .omit_null_fields = true }, .{}));
        }
    }
}

test "the TOML and YAML writers refuse an integer beyond 128 bits" {
    const Wide = struct { x: u128, l: []const u256 };
    const top: u128 = std.math.maxInt(i128);
    try expectWritesBack(zerde.toml, Wide, .{ .x = top, .l = &.{top} }, .{});
    try expectWritesBack(zerde.yaml, Wide, .{ .x = top, .l = &.{top} }, .{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ zerde.toml, zerde.yaml }) |Format| {
        const E = enum(u128) { a, _ };
        const P = packed struct(u128) { x: u128 };
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { x: u128 }{ .x = top + 1 }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, Wide{ .x = 0, .l = &.{top + 1} }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { e: []const E }{ .e = &.{@fromBackingInt(@intCast(top + 1))} }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { e: E }{ .e = @fromBackingInt(@intCast(top + 1)) }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { p: []const P }{ .p = &.{.{ .x = top + 1 }} }));
    }
}

test "a YAML integer beyond 128 bits is refused, not read as text" {
    const nines: [41]u8 = @splat('9');
    for ([_][]const u8{ &nines, "-" ++ &@as([41]u8, @splat('9')), "0x1" ++ &@as([32]u8, @splat('f')) }) |number| {
        const input = try std.fmt.allocPrint(allocator, "x: {s}\n", .{number});
        defer allocator.free(input);
        try expectDocumentError(zerde.yaml, error.InvalidNumber, input);
        // As a string it is written quoted, and so is a key.
        try expectWritesBack(zerde.yaml, struct { x: []const u8 }, .{ .x = number }, .{});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.yaml.writeKey(&out.writer, number);
        try std.testing.expectEqual('"', out.written()[0]);
    }
    // Digits and then a letter are text, however many.
    try expectDocument(zerde.yaml, "a: " ++ &@as([41]u8, @splat('9')) ++ "x\n", "{\"a\":\"" ++ &@as([41]u8, @splat('9')) ++ "x\"}");
}

test "a TOML or YAML number reads into a float wider than a double without rounding" {
    inline for (.{ f80, f128, c_longdouble }) |Wide| {
        const Doc = struct { x: Wide, l: []const Wide };
        const tiny: Wide = 0.1;
        try expectWritesBack(zerde.toml, Doc, .{ .x = tiny, .l = &.{ tiny, -1.5 } }, .{});
        try expectWritesBack(zerde.yaml, Doc, .{ .x = tiny, .l = &.{ tiny, -1.5 } }, .{});
    }
    // An integer is rounded once: by way of an `f128` this one would round down to 2^126.
    const big: i128 = (1 << 126) + (1 << 73) + 1;
    var source: [64]u8 = undefined;
    const rounded = try zerde.parseSlice(zerde.yaml, struct { x: f64 }, allocator, try std.fmt.bufPrint(&source, "x: {d}\n", .{big}));
    try std.testing.expectEqual(@as(u64, 0x47d0000000000001), @as(u64, @bitCast(rounded.x)));
    try std.testing.expectEqual(rounded.x, (try zerde.parseSlice(zerde.toml, struct { x: f64 }, allocator, try std.fmt.bufPrint(&source, "x = {d}\n", .{big}))).x);
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, struct { x: f16 }, allocator, "x = 100000\n"));
    const Doc = struct { x: f128 };
    try std.testing.expectEqual(@as(f128, 9007199254740993), (try zerde.parseSlice(zerde.yaml, Doc, allocator, "x: 9007199254740993\n")).x);
    try std.testing.expectEqual(@as(f128, 1e999), (try zerde.parseSlice(zerde.yaml, Doc, allocator, "x: 1e999\n")).x);
    try std.testing.expectEqual(@as(f128, 1e999), (try zerde.parseSlice(zerde.toml, Doc, allocator, "x = 1e999\n")).x);
    try std.testing.expectEqual(std.math.inf(f128), (try zerde.parseSlice(zerde.toml, Doc, allocator, "x = inf\n")).x);
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, Doc, allocator, "x = 1e99999\n"));
}

test "a repeated YAML key is reported at its own line" {
    for ([_]struct { []const u8, usize }{
        .{ "a: 1\na: 2\nb: 3\nc: 4\n", 5 },
        .{ "a: 1\na: 2\n", 5 },
        .{ "a: 1\na:\n  x: 1\nb: 2\n", 5 },
        .{ "- a: 1\n  a: 2\n", 9 },
    }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.DuplicateField, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, case[0], &diagnostic, .{}, .{}));
        try std.testing.expectEqual(@as(?usize, case[1]), diagnostic.location.offset);
    }
}

test "TOML ignores space inside a header's brackets" {
    try expectDocument(zerde.toml, "[ a . b ]\nx = 1\n[[ c ]]\n", "{\"a\":{\"b\":{\"x\":1}},\"c\":[{}]}");
}

// ---- A dynamic value is written whole or refused -------------------------------------------------------------------------------------

/// `json` as a value in `Format`, or the error of the write.
fn transcodeFromJson(comptime Format: type, json: []const u8, out: *std.Io.Writer) !void {
    var value = try zerde.value.parseSlice(zerde.json, allocator, json);
    defer value.deinit(allocator);
    try zerde.value.serialize(Format, out, value);
}

fn expectTranscodeError(comptime Format: type, expected: anyerror, json: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(expected, transcodeFromJson(Format, json, &out.writer));
}

test "a TOML write of a dynamic value drops nothing: what TOML cannot hold is an error" {
    try expectTranscodeError(zerde.toml, error.TomlInlineTableUnsupported, "{\"b\":[1,{\"c\":2}]}");
    try expectTranscodeError(zerde.toml, error.TomlInlineTableUnsupported, "{\"b\":[{\"c\":2},1]}");
    try expectTranscodeError(zerde.toml, error.TomlInlineTableUnsupported, "{\"b\":[[{\"c\":2}]]}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"b\":[null]}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"b\":null}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"a\":{\"b\":null}}");
}

test "a dynamic value's keys, text and numbers are refused where the format cannot hold them" {
    try expectTranscodeError(zerde.bson, error.InvalidBsonKey, "{\"a\\u0000b\":1}");
    try expectTranscodeError(zerde.zon, error.InvalidZonKey, "{\"a\\u0000b\":1}");
    try expectTranscodeError(zerde.zon, error.InvalidZonKey, "{\"\":1}");
    try expectTranscodeError(zerde.cbor, error.CborIntegerOutOfRange, "-170141183460469231731687303715884105728");
    try expectTranscodeError(zerde.msgpack, error.IntegerOverflow, "18446744073709551616");
    try expectTranscodeError(zerde.bson, error.BsonIntegerOutOfRange, "{\"a\":9223372036854775808}");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_]f64{ std.math.inf(f64), std.math.nan(f64) }) |n| {
        try std.testing.expectError(error.NonFiniteFloat, zerde.value.serialize(zerde.json, &out.writer, .{ .float = n }));
    }
    const text: zerde.Value = .{ .string = .{ .bytes = "\xff", .allocated = false } };
    var in_value = [_]zerde.value.Entry{.{ .key = .{ .bytes = "k", .allocated = false }, .value = text }};
    var in_key = [_]zerde.value.Entry{.{ .key = .{ .bytes = "\xff", .allocated = false }, .value = .null }};
    var in_table = [_]zerde.value.Entry{.{ .key = .{ .bytes = "\xff", .allocated = false }, .value = .{ .object = &.{} } }};
    inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack }) |Format| {
        try std.testing.expectError(error.InvalidUtf8, zerde.value.serialize(Format, &out.writer, .{ .object = &in_value }));
        try std.testing.expectError(error.InvalidUtf8, zerde.value.serialize(Format, &out.writer, .{ .object = &in_table }));
        if (Format != zerde.toml) try std.testing.expectError(error.InvalidUtf8, zerde.value.serialize(Format, &out.writer, .{ .object = &in_key }));
    }
}

test "a MessagePack write takes each integer that MessagePack holds, whatever the sign of its type" {
    inline for (.{ .{ std.math.maxInt(i64), "\xcf\x7f\xff\xff\xff\xff\xff\xff\xff" }, .{ 1 << 63, "\xcf\x80\x00\x00\x00\x00\x00\x00\x00" }, .{ std.math.maxInt(u64), "\xcf\xff\xff\xff\xff\xff\xff\xff\xff" }, .{ std.math.minInt(i64), "\xd3\x80\x00\x00\x00\x00\x00\x00\x00" } }) |case| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serialize(zerde.msgpack, &out.writer, .{ .integer = case[0] });
        try std.testing.expectEqualStrings(case[1], out.written());
        try zerde.serialize(zerde.msgpack, &out.writer, @as(i128, case[0]));
        try std.testing.expectEqualStrings(case[1] ++ case[1], out.written());
        try std.testing.expectEqual(@as(i128, case[0]), try zerde.parseSlice(zerde.msgpack, i128, allocator, case[1]));
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.IntegerOverflow, zerde.serialize(zerde.msgpack, &out.writer, @as(i128, std.math.minInt(i64) - 1)));
}

test "a dynamic value writes every TOML table path that the reader takes" {
    for ([_]usize{ 65, 127 }) |parts| {
        const path = try pieceRepeated("a.", parts - 1);
        defer allocator.free(path);
        const input = try std.mem.concat(allocator, u8, &.{ "[", path, "a]\nb = 1\n" });
        defer allocator.free(input);
        var value = try zerde.value.parseSlice(zerde.toml, allocator, input);
        defer value.deinit(allocator);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serialize(zerde.toml, &out.writer, value);
        var back = try zerde.value.parseSlice(zerde.toml, allocator, out.written());
        defer back.deinit(allocator);
        try std.testing.expect(value.eql(back));
        // One table more is refused by both.
        if (parts == 127) {
            var entry = [_]zerde.value.Entry{.{ .key = .{ .bytes = "a", .allocated = false }, .value = value }};
            try std.testing.expectError(error.TomlNestingTooDeep, zerde.value.serialize(zerde.toml, &out.writer, .{ .object = &entry }));
            const deeper = try std.mem.concat(allocator, u8, &.{ "[a.", path, "a]\nb = 1\n" });
            defer allocator.free(deeper);
            try std.testing.expectError(error.TomlNestingTooDeep, zerde.value.parseSlice(zerde.toml, allocator, deeper));
        }
    }
}

test "a type with a hook for one direction has its options checked and used in the other" {
    const Child = struct { text: []const u8 };
    const Encoded = struct {
        child: Child,
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.writeText(self.child.text);
        }
    };
    const bound = .{ .fields = .{ .text = .{ .max_len = 4 } } };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSliceWith(zerde.json, Encoded, allocator, "{\"child\":{\"text\":\"longer\"}}", bound, .{}));
    const Decoded = struct {
        child: Child,
        pub fn zerdeDecode(_: std.mem.Allocator, _: anytype) anyerror!@This() {
            return .{ .child = .{ .text = "" } };
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, Decoded{ .child = .{ .text = "x" } }, .{ .fields = .{ .text = .{ .rename = "t" } } }, .{});
    try std.testing.expectEqualStrings("{\"child\":{\"t\":\"x\"}}", out.written());
}

test "a dynamic value keeps a float a float" {
    inline for (.{ zerde.json, zerde.zon }) |Format| {
        for ([_]f64{ 2.0, -0.0, 1e39, 5e-324 }) |n| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.value.serialize(Format, &out.writer, .{ .float = n });
            const back = try zerde.value.parseSlice(Format, allocator, out.written());
            try std.testing.expectEqual(@as(u64, @bitCast(n)), @as(u64, @bitCast(back.float)));
        }
    }
}

/// Builds random dynamic values in an arena.
const RandomValue = struct {
    random: std.Random,
    arena: std.mem.Allocator,

    const texts = [_][]const u8{ "", "a", "b c", "\"", "\\", "\n", "\t", "\x00", "\x1f", "\x7f", "\u{85}", "\u{2028}", "\u{feff}x", "é", "😀", "null", "true", "yes", "1", "1e3", "-", "- a", "a: b", "a #b", "#", "'", "[", "{", "...", "---", " x", "x ", ".inf", "~", "=", "." };
    const integers = [_]i128{ 0, 1, -1, 127, 128, -128, -129, 255, 256, 65535, 65536, -32768, -32769, 1 << 31, (1 << 31) - 1, -(1 << 31) - 1, 1 << 63, (1 << 63) - 1, -(1 << 63), 1 << 64, std.math.maxInt(i128), std.math.minInt(i128) };
    const floats = [_]f64{ 0.0, -0.0, 1.0, 0.1, -2.5, 1e21, 1e-7, 1e300, 5e-324, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64) };

    fn text(self: RandomValue) !zerde.value.Bytes {
        var bytes: std.ArrayList(u8) = .empty;
        for (0..self.random.uintLessThan(usize, 3)) |_| try bytes.appendSlice(self.arena, texts[self.random.uintLessThan(usize, texts.len)]);
        return .{ .bytes = bytes.items, .allocated = false };
    }

    fn any(self: RandomValue, depth: usize) anyerror!zerde.Value {
        return switch (self.random.uintLessThan(u8, if (depth == 0) 6 else 10)) {
            0 => .null,
            1 => .{ .bool = self.random.boolean() },
            2 => .{ .integer = integers[self.random.uintLessThan(usize, integers.len)] },
            3 => .{ .float = floats[self.random.uintLessThan(usize, floats.len)] },
            4, 5 => .{ .string = try self.text() },
            6, 7 => blk: {
                const items = try self.arena.alloc(zerde.Value, self.random.uintLessThan(usize, 4));
                for (items) |*item| item.* = try self.any(depth - 1);
                break :blk .{ .array = items };
            },
            else => try self.object(depth),
        };
    }

    /// An object whose keys differ, since every read refuses a repeated key.
    fn object(self: RandomValue, depth: usize) anyerror!zerde.Value {
        var entries: std.ArrayList(zerde.value.Entry) = .empty;
        adding: for (0..self.random.uintLessThan(usize, 5)) |_| {
            const key = try self.text();
            for (entries.items) |entry| if (std.mem.eql(u8, entry.key.bytes, key.bytes)) continue :adding;
            try entries.append(self.arena, .{ .key = key, .value = try self.any(depth -| 1) });
        }
        return .{ .object = entries.items };
    }
};

/// `value` as `Format` reads it back: TOML puts the tables of an object after its other members, and ZON has one form for an empty
/// array and an empty object.
fn asReadBack(comptime Format: type, arena: std.mem.Allocator, value: zerde.Value) anyerror!zerde.Value {
    switch (value) {
        .array => |items| {
            if (Format == zerde.zon and items.len == 0) return .{ .object = &.{} };
            const copy = try arena.alloc(zerde.Value, items.len);
            for (copy, items) |*item, from| item.* = try asReadBack(Format, arena, from);
            return .{ .array = copy };
        },
        .object => |entries| {
            const copy = try arena.alloc(zerde.value.Entry, entries.len);
            for (copy, entries) |*entry, from| entry.* = .{ .key = from.key, .value = try asReadBack(Format, arena, from.value) };
            if (Format == zerde.toml) std.sort.insertion(zerde.value.Entry, copy, {}, struct {
                fn less(_: void, a: zerde.value.Entry, b: zerde.value.Entry) bool {
                    return !isTable(a.value) and isTable(b.value);
                }
                fn isTable(member: zerde.Value) bool {
                    return switch (member) {
                        .object => true,
                        .array => |items| items.len > 0 and items[0] == .object,
                        else => false,
                    };
                }
            }.less);
            return .{ .object = copy };
        },
        else => return value,
    }
}

test "a random dynamic value is refused by a write or reads back equal, in every format" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(1);
    const builder: RandomValue = .{ .random = prng.random(), .arena = arena };
    var written: [7]usize = @splat(0);
    for (0..3_000) |_| {
        defer _ = arena_state.reset(.retain_capacity);
        const value = try builder.object(3);
        inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack }, 0..) |Format, index| {
            var out: std.Io.Writer.Allocating = .init(arena);
            if (zerde.value.serialize(Format, &out.writer, value)) |_| {
                written[index] += 1;
                const back = try zerde.value.parseSlice(Format, arena, out.written());
                if (!(try asReadBack(Format, arena, value)).eql(back)) {
                    std.debug.print("{s}:\n{s}\n", .{ @typeName(Format), out.written() });
                    return error.TestUnexpectedResult;
                }
            } else |_| {}
        }
    }
    // The check means something only where a write succeeds.
    for (written) |count| try std.testing.expect(count > 300);
}

// ---- costs that an input could choose --------------------------------------------------------------------------

/// An allocator that counts the bytes it was asked for and the most that were in use.
const Counting = struct {
    child: std.mem.Allocator = allocator,
    total: usize = 0,
    used: usize = 0,
    peak: usize = 0,

    fn allocatorOf(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn note(self: *Counting, old: usize, new: usize) void {
        self.total += new -| old;
        self.used = self.used - old + new;
        self.peak = @max(self.peak, self.used);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.note(0, len);
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, len, ret)) return false;
        self.note(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.child.rawRemap(memory, alignment, len, ret) orelse return null;
        self.note(memory.len, len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret);
        self.note(memory.len, 0);
    }
};

/// The seconds of processor time that `call` takes.
fn secondsOf(call: anytype) !f64 {
    const io = std.testing.io;
    const start = std.Io.Timestamp.now(io, .cpu_process);
    try call.run();
    return @as(f64, @floatFromInt(start.durationTo(std.Io.Timestamp.now(io, .cpu_process)).nanoseconds)) / std.time.ns_per_s;
}

test "a short number that needs a long power costs little in every text format, at any float width" {
    // `std.fmt.parseFloat` takes some 2.7 ms for one of these in ReleaseFast, so the 32,000 here would take more than a minute.
    const count = 8000;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    for (0..count) |index| try list.appendSlice(allocator, if (index == 0) "1e-4900" else ",1e-4900");
    const Call = struct {
        items: []const u8,
        fn run(self: @This()) !void {
            inline for (.{
                .{ zerde.json, "{\"x\":[", "]}" }, .{ zerde.toml, "x = [", "]\n" }, .{ zerde.yaml, "x: [", "]\n" }, .{ zerde.zon, ".{ .x = .{", "} }" },
            }) |case| {
                const input = try std.mem.concat(allocator, u8, &.{ case[1], self.items, case[2] });
                defer allocator.free(input);
                const value = try zerde.parseSlice(case[0], struct { x: []const f128 }, allocator, input);
                defer zerde.free(allocator, value);
                try std.testing.expectEqual(@as(f128, 1e-4900), value.x[count - 1]);
            }
        }
    };
    try std.testing.expect(try secondsOf(Call{ .items = list.items }) < 30);
}

test "ZON names that collide in Zig's own hash table cost what other names cost" {
    // Wyhash with seed 0 multiplies by zero for these, whatever the other bytes are.
    var seconds: [2]f64 = undefined;
    for (&seconds, [_][2][]const u8{ .{ "\\xd1~\\x04\\xe7", "\\xdb(\\xb4\\xa1" }, .{ "\\xd1~\\x03\\xe7", "\\xdb(\\xb4\\xa0" } }) |*time, parts| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, ".{ .x = .{");
        for (0..20_000) |index| try input.print(allocator, ".@\"{s}{x:0>4}{s}AAAA\"=1,", .{ parts[0], index, parts[1] });
        try input.appendSlice(allocator, "} }");
        const Call = struct {
            input: []const u8,
            fn run(self: @This()) !void {
                _ = try zerde.parseSlice(zerde.zon, struct {}, allocator, self.input);
            }
        };
        time.* = try secondsOf(Call{ .input = input.items });
    }
    try std.testing.expect(seconds[1] < 4 * seconds[0] + 0.05);
}

test "ZON refuses a document of invalid words at the first, with memory near what the text takes" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, ".{");
    for (0..50_000) |_| try input.appendSlice(allocator, "x,");
    try input.appendSlice(allocator, "}");
    var counting: Counting = .{};
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.ParseZon, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, counting.allocatorOf(), input.items, &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?usize, 2), diagnostic.location.offset);
    // The tokens and nodes of the tree are some 40 bytes for each two of input; the error list was 176.
    try std.testing.expect(counting.peak < 60 * input.items.len);
}

test "ZON refuses what is not ZON in a field that nothing declares, and says where" {
    for ([_]struct { []const u8, usize }{
        .{ ".{ .x = y }", 8 },         .{ ".{ .x = Foo{ .a = 1 } }", 8 },        .{ ".{ .x = a.B{1} }", 9 },                        .{ ".{ .x = -y }", 8 },     .{ ".{ .x = -0 }", 9 },          .{ ".{ .x = 01 }", 8 },
        .{ ".{ .x = 1__0 }", 10 },     .{ ".{ .x = 0b12 }", 11 },                .{ ".{ .x = 'ab' }", 10 },                         .{ ".{ .x = 1 + 1 }", 10 }, .{ ".{ .x = (1) }", 8 },         .{ ".{ .x = {} }", 8 },
        .{ ".{ .x = @\"true\" }", 8 }, .{ ".{ .x = .{ .a = 1, .a = 2 } }", 12 }, .{ ".{ .x = .{ .a = 1, .@\"\\x61\" = 2 } }", 12 }, .{ ".{ .@\"\" = 1 }", 4 },  .{ ".{ .@\"a\\x00\" = 1 }", 4 }, .{ ".{ .@\"a\\q\" = 1 }", 8 },
        .{ ".{ .x = -\"a\" }", 8 },    .{ ".{ .x = .@\"\\q\" }", 12 },
    }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.ParseZon, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, case[0], &diagnostic, .{}, .{}));
        errdefer std.debug.print("{s}: {?d}\n", .{ case[0], diagnostic.location.offset });
        try std.testing.expectEqual(@as(?usize, case[1]), diagnostic.location.offset);
    }
}

test "ZON finds a repeated name among many, in any spelling, and reads the names between" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, ".{");
    for (0..40) |index| try input.print(allocator, ".n{d} = {d}, .@\"\\x6d{d}\" = {d},", .{ index, index, index, index });
    const len = input.items.len;
    try input.appendSlice(allocator, "}");
    const value = try zerde.parseSlice(zerde.zon, struct { n39: u8, m0: u8, m39: u8 }, allocator, input.items);
    try std.testing.expectEqual(.{ @as(u8, 39), @as(u8, 0), @as(u8, 39) }, .{ value.n39, value.m0, value.m39 });
    for ([_][]const u8{ ".n20 = 1}", ".m20 = 1}", ".@\"\\x6e7\" = 1}" }) |tail| {
        input.shrinkRetainingCapacity(len);
        try input.appendSlice(allocator, tail);
        try std.testing.expectError(error.ParseZon, zerde.parseSlice(zerde.zon, struct {}, allocator, input.items));
    }
}

test "ZON reads an integer in every base into integer and float fields of every width" {
    inline for (.{ f16, f32, f64, f80, f128 }) |F| {
        inline for (.{ .{ "0b101", 5 }, .{ "0o17", 15 }, .{ "-0x10", -16 }, .{ "1_000", 1000 }, .{ "'a'", 97 }, .{ "-7", -7 } }) |case| {
            try std.testing.expectEqual(@as(F, case[1]), try zerde.parseSlice(zerde.zon, F, allocator, case[0]));
            try std.testing.expectEqual(@as(i32, case[1]), try zerde.parseSlice(zerde.zon, i32, allocator, case[0]));
        }
    }
    try std.testing.expectEqual(@as(f64, 2.1793040759636142e20), try zerde.parseSlice(zerde.zon, f64, allocator, "0xbd064571069369ab2"));
    try std.testing.expectEqual(@as(f64, 11.814031068331326), try zerde.parseSlice(zerde.zon, f64, allocator, "0xb.d064571069369ab2"));
    try std.testing.expectEqual(@as(f64, 0x1p66), try zerde.parseSlice(zerde.zon, f64, allocator, "0o10000000000000000000000"));
    try std.testing.expectEqual(@as(i128, std.math.minInt(i128)), try zerde.parseSlice(zerde.zon, i128, allocator, "-0x80000000000000000000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, i128, allocator, "0x80000000000000000000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, u64, allocator, "0x10000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, u8, allocator, "-1"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.zon, f16, allocator, "65536"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.zon, f128, allocator, "1e5000"));
}

const OpenCode = enum(u16) { ok = 1, _ };
const OpenSigned = enum(i32) { ok = 1, _ };

test "every value of a non-exhaustive enum has a place on the wire, named or not" {
    try std.testing.expectEqual(u16, wire.Wire(OpenCode));
    try std.testing.expectEqual(i32, wire.Wire(OpenSigned));
    try std.testing.expectEqual(u8, wire.Wire(enum(u3) { a, _ }));
    try std.testing.expectEqual(u64, wire.Wire(enum(usize) { a, _ }));
    try std.testing.expectEqual(i64, wire.Wire(enum(isize) { a, _ }));
    try std.testing.expectEqual(u8, wire.Wire(enum(u16) { a, b = 255 }));
    var buffer: [64]u8 align(16) = undefined;
    const base = @intFromPtr(&buffer);
    const memory: wire.Memory = .{ .base = base, .regions = &.{&buffer} };
    inline for (.{ OpenCode, OpenSigned }) |E| {
        const T = struct { code: E };
        const Tag = @typeInfo(E).@"enum".tag_type;
        inline for (.{ std.math.minInt(Tag), 1, 257, std.math.maxInt(Tag) }) |number| {
            var arena = std.heap.FixedBufferAllocator.init(&buffer);
            const json = std.fmt.comptimePrint("{{\"code\":{d}}}", .{number});
            const got = try wire.decode(zerde.json, T, &arena, base, json, .{ .enum_repr = .integer }, .{});
            try std.testing.expectEqual(@as(Tag, number), got.code);
            const back = try wire.fromWire(T, null, arena.allocator(), memory, got);
            try std.testing.expectEqual(@as(Tag, number), @backingInt(back.code));
            try std.testing.expectEqual(got, try wire.toWire(T, arena.allocator(), base, back));
        }
    }
}

test "a check under a wire read sees the sentinel of an array" {
    const Named = struct {
        name: [4:7]u16,
        pub fn check(self: @This()) !void {
            if (self.name[4] != 7) return error.NoSentinel;
        }
    };
    var buffer: [64]u8 align(16) = undefined;
    @memset(&buffer, 0);
    var arena = std.heap.FixedBufferAllocator.init(&buffer);
    const got = try wire.decode(zerde.json, Named, &arena, @intFromPtr(&buffer), "{\"name\":[1,1,1,1]}", .{}, .{});
    try std.testing.expectEqual([4]u16{ 1, 1, 1, 1 }, got.name);
}

/// A member whose hook reads a type with extras into memory that is gone when the hook returns.
fn Passing(comptime Raw: type) type {
    return struct {
        count: u8,
        const Inner = struct {
            a: u8,
            rest: Raw,
            pub const serde = .{ .extras = "rest" };
        };
        pub fn zerdeDecode(_: std.mem.Allocator, reader: anytype) anyerror!@This() {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            return .{ .count = (try reader.readTyped(Inner, arena.allocator(), .{})).a };
        }
    };
}

test "a decode hook may read a type with extras through an allocator of its own" {
    const Json = struct {
        items: []const Passing(zerde.json.Raw),
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const json = try zerde.parseSlice(zerde.json, Json, allocator, "{\"items\":[{\"a\":1,\"long_name\":2},{\"a\":2,\"b\":[3]}],\"z\":4}");
    defer zerde.free(allocator, json);
    try std.testing.expectEqual(@as(u8, 2), json.items[1].count);
    try std.testing.expectEqualStrings("{\"z\":4}", json.rest.bytes);

    const Cbor = struct {
        items: []const Passing(zerde.cbor.Raw),
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const cbor = try zerde.parseSlice(zerde.cbor, Cbor, allocator, &.{ 0xa2, 0x65, 'i', 't', 'e', 'm', 's', 0x82, 0xa2, 0x61, 'a', 1, 0x61, 'b', 2, 0xa2, 0x61, 'a', 2, 0x61, 'c', 3, 0x61, 'z', 4 });
    defer zerde.free(allocator, cbor);
    try std.testing.expectEqual(@as(u8, 2), cbor.items[1].count);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 4 }, cbor.rest.bytes);
}

test "an extra may not stand in for a declared member that a write in key order leaves out" {
    const Json = struct {
        a: ?u8 = null,
        d: u8,
        z: ?u8 = null,
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest", .omit_null_fields = true };
    };
    const Cbor = struct {
        a: ?u8 = null,
        d: u8,
        z: ?u8 = null,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest", .omit_null_fields = true };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_][]const u8{ "{\"a\":1}", "{\"z\":1}" }) |rest| {
        inline for (.{ false, true }) |canonical| {
            try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, Json{ .d = 2, .rest = .{ .bytes = rest } }, .{}, .{ .canonical = canonical }));
        }
    }
    for ([_]u8{ 'a', 'z' }) |name| {
        const rest = [_]u8{ 0xa1, 0x61, name, 1 };
        inline for (.{ false, true }) |deterministic| {
            try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, Cbor{ .d = 2, .rest = .{ .bytes = &rest } }, .{}, .{ .deterministic = deterministic }));
        }
    }
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Json{ .d = 2, .rest = .{ .bytes = "{\"b\":1,\"e\":3}" } }, .{}, .{ .canonical = true });
    try std.testing.expectEqualStrings("{\"b\":1,\"d\":2,\"e\":3}", out.written());
}

test "a resumable decoder may move between two chunks" {
    const T = struct {
        hash: [6]u8,
        tail: [2:9]u8,
        name: []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var out = try writeCbor(T{ .hash = "abcdef".*, .tail = .{ 'g', 'h' }, .name = "ijk" }, .{}, .{ .deterministic = true });
    defer out.deinit();
    const Decoder = zerde.resumable.Decoder(T, .{}, cfg);
    var current = try allocator.create(Decoder);
    current.* = Decoder.init(.{}, arena.allocator());
    defer allocator.destroy(current);
    for (out.written()) |byte| {
        _ = try current.feed(&.{byte});
        const next = try allocator.create(Decoder);
        next.* = current.*;
        current.* = undefined;
        allocator.destroy(current);
        current = next;
    }
    const got = try current.finish();
    try std.testing.expectEqualStrings("abcdef", &got.hash);
    try std.testing.expectEqualStrings("gh", &got.tail);
    try std.testing.expectEqual(@as(u8, 9), got.tail[2]);
    try std.testing.expectEqualStrings("ijk", got.name);
}

test "a resumable read takes memory for a string as its bytes arrive" {
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    const len = 1_000_000;
    var counting: Counting = .{};
    var arena: std.heap.ArenaAllocator = .init(counting.allocatorOf());
    defer arena.deinit();
    var decoder = zerde.resumable.Decoder([]const u8, .{}, cfg).init(.{}, arena.allocator());
    // The head of a text of a million bytes, and none of them.
    try std.testing.expect(!try decoder.feed(&.{ 0x7a, 0x00, 0x0f, 0x42, 0x40 }));
    try std.testing.expect(counting.peak <= 128 * 1024);
    const text = try allocator.alloc(u8, len);
    defer allocator.free(text);
    for (text, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    var at: usize = 0;
    while (at < len) : (at += 999) {
        const done = try decoder.feed(text[at..@min(len, at + 999)]);
        try std.testing.expectEqual(at + 999 >= len, done);
    }
    try std.testing.expectEqualStrings(text, try decoder.finish());
}

test "nested container keys are made canonical once, and a repeat inside one is found" {
    const Skips = struct { a: ?u8 = null };
    // {"b": {{...{h'00...': 0}...: 0}: 0}}: each map is the key of the one around it.
    const depth = 120;
    const payload = 20_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'b' });
    try input.appendNTimes(allocator, 0xa1, depth);
    try input.appendSlice(allocator, &.{ 0x59, payload >> 8, payload & 0xff });
    try input.appendNTimes(allocator, 0, payload + depth);
    var counting: Counting = .{};
    _ = try zerde.parseSlice(zerde.cbor, Skips, counting.allocatorOf(), input.items);
    try std.testing.expect(counting.total < 20 * payload);
    // The two inner maps with the keys 1 and 1 (`0x18 0x01` is another spelling), as a key and as a key in a key.
    const repeat = [_]u8{ 0xa2, 0x01, 0x00, 0x18, 0x01, 0x00 };
    try expectCborError(Skips, error.DuplicateField, &([_]u8{ 0xa1, 0x61, 'b', 0xa1 } ++ repeat ++ [_]u8{0x00}));
    try expectCborError(Skips, error.DuplicateField, &([_]u8{ 0xa1, 0x61, 'b', 0xa1, 0xa1 } ++ repeat ++ [_]u8{ 0x00, 0x00 }));
    // A map that comes after such a key records its own keys again.
    try expectCborError(Skips, error.DuplicateField, &.{ 0xa1, 0x61, 'b', 0xa3, 0xa1, 0x01, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00 });
    // Entries in order and out of order give one key.
    try expectCborError(Skips, error.DuplicateField, &.{ 0xa1, 0x61, 'b', 0xa2, 0xa2, 0x01, 0x00, 0x02, 0x00, 0x00, 0xa2, 0x02, 0x00, 0x01, 0x00, 0x00 });
}

test "canonicalizeInto reads a key in chunks once, however many of them are empty" {
    const others = 20_000;
    const chunks = 200_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{0xbf});
    for (0..others) |index| {
        // The key in chunks sorts among the middle of the others.
        if (index == others / 2) {
            try input.appendSlice(allocator, &.{ 0x5f, 0x42, 0x80, 0x00 });
            try input.appendNTimes(allocator, 0x40, chunks);
            try input.appendSlice(allocator, &.{ 0x41, 0x01, 0xff, 0x00 });
        }
        const key: u16 = @truncate(index *% 40503);
        try input.appendSlice(allocator, &.{ 0x43, @intCast(key >> 8), @intCast(key & 0xff), 0x00, 0x00 });
    }
    try input.append(allocator, 0xff);
    const dst = try allocator.alloc(u8, input.items.len);
    defer allocator.free(dst);
    const scratch = try allocator.alloc(u8, zerde.cbor.canonicalScratchSize(others + 1));
    defer allocator.free(scratch);
    const expected = try zerde.cbor.canonicalize(allocator, input.items);
    defer allocator.free(expected);
    const Call = struct {
        dst: []u8,
        scratch: []u8,
        input: []const u8,
        expected: []const u8,
        fn run(self: @This()) !void {
            // An output of exactly the result's length has room for the joined keys.
            try std.testing.expectEqualSlices(u8, self.expected, try zerde.cbor.canonicalizeInto(self.dst[0..self.expected.len], self.scratch, self.input));
        }
    };
    // Some 20,000 comparisons with the long key, each a walk over 200,000 chunks, would be billions of steps.
    try std.testing.expect(try secondsOf(Call{ .dst = dst, .scratch = scratch, .input = input.items, .expected = expected }) < 5);
}

test "a Value as TOML is refused when its table headers grow out of proportion, and not when it is only large" {
    const key: [10_000]u8 = @splat('k');
    var discard: std.Io.Writer.Discarding = .init(&.{});
    inline for (.{ .{ 5_000, true }, .{ 7_000, false } }) |case| {
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(allocator);
        try json.print(allocator, "{{\"{s}\":[{{}}", .{key});
        for (1..case[0]) |_| try json.appendSlice(allocator, ",{}");
        try json.appendSlice(allocator, "]}");
        var value = try zerde.value.parseSlice(zerde.json, allocator, json.items);
        defer value.deinit(allocator);
        const result = zerde.value.serialize(zerde.toml, &discard.writer, value);
        if (case[1]) try result else try std.testing.expectError(error.TomlHeadersTooLarge, result);
    }
    // More header bytes than the fixed part, for as many tables: the path is short, so the room grows with them.
    const item: zerde.Value = .{ .object = &.{} };
    const items = try allocator.alloc(zerde.Value, 700_000);
    defer allocator.free(items);
    @memset(items, item);
    var entries = [_]zerde.value.Entry{.{ .key = .{ .bytes = &@as([100]u8, @splat('m')), .allocated = false }, .value = .{ .array = items } }};
    try zerde.value.serialize(zerde.toml, &discard.writer, .{ .object = &entries });
}

test "max_items counts the keys and values of a TOML and a YAML document, as in JSON" {
    // The root, two keys and two values in it, two items, and the key and value of the table: 9.
    inline for (.{
        .{ zerde.json, "{\"a\":[1,2],\"t\":{\"b\":3}}" }, .{ zerde.toml, "a = [1, 2]\n[t]\nb = 3\n" }, .{ zerde.toml, "a = [1, 2]\nt.b = 3\n" }, .{ zerde.yaml, "a: [1, 2]\nt:\n  b: 3\n" }, .{ zerde.yaml, "a:\n  - 1\n  - 2\nt:\n  b: 3\n" },
    }) |case| {
        const Items = struct { a: [2]u16, t: struct { b: u8 } };
        const got = try zerde.parseSliceWith(case[0], Items, allocator, case[1], .{}, .{ .max_items = 9 });
        try std.testing.expectEqual(@as(u8, 3), got.t.b);
        try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(case[0], Items, allocator, case[1], .{}, .{ .max_items = 8 }));
    }
}

test "a long dotted TOML path takes the memory of one place for each table" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.append(allocator, '[');
    for (0..20_000) |_| try input.appendSlice(allocator, "a.");
    try input.appendSlice(allocator, "a]\n");
    var counting: Counting = .{};
    _ = try zerde.parseSlice(zerde.toml, struct {}, counting.allocatorOf(), input.items);
    try std.testing.expect(counting.peak < 110 * input.items.len);
}

test "a diagnostic for an integer type that i128 does not hold names no limit" {
    inline for (.{ u128, u200, i256 }) |T| try expectRangeText(T, "value is out of range");
    try expectRangeText(u64, "value must be within [0, 18446744073709551615]");
    try expectRangeText(i128, "value must be within [-170141183460469231731687303715884105728, 170141183460469231731687303715884105727]");
}

fn expectRangeText(comptime T: type, expected: []const u8) !void {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSliceWithDiagnostics(zerde.json, struct { n: T }, allocator, "{\"n\":1e80}", &diagnostic, .{}, .{}));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try diagnostic.format(&out.writer, error.IntegerOverflow);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), expected));
}

test "a streaming canonical JSON write refuses a repeated empty key" {
    const Pairs = struct {
        second: []const u8,
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.beginMap(2);
            try encoder.writeText("");
            try encoder.writeInt(0);
            try encoder.writeText(self.second);
            try encoder.writeInt(1);
            try encoder.endMap();
        }
    };
    try expectJsonText("{\"\":0,\"a\":1}", Pairs{ .second = "a" }, .{}, .{ .canonical = true });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, Pairs{ .second = "" }, .{}, .{ .canonical = true }));
}
