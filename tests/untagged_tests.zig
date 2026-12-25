//! Untagged unions (`serde.union_repr = .untagged`): the variant is chosen by the kind of the value in the input, and a write puts out the
//! payload alone.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("untagged_support.zig");
const allocator = std.testing.allocator;
const Num2 = support.Num2;
const IntOnly = support.IntOnly;
const U8OrFloat = support.U8OrFloat;
const Scalar = support.Scalar;
const Member = support.Member;
const Item = support.Item;
const Items = support.Items;
const Json = support.Json;
const TextOrBlob = support.TextOrBlob;
const Mode = support.Mode;
const cborBytes = support.cborBytes;
const det = support.det;
const strict = support.strict;
const readJson = support.readJson;
const readCbor = support.readCbor;

const KindSet = std.EnumSet(zerde.DiagnosticKind);

fn kinds(comptime list: []const zerde.DiagnosticKind) KindSet {
    return KindSet.initMany(list);
}

// ---- the types ----------------------------------------------------------------------------------------------------

const FloatOnly = union(enum) {
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const U32OrFloat = union(enum) {
    integer: u32,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

const Level = enum(u8) {
    low = 1,
    pub const serde = .{ .enum_repr = .integer };
};

const EnumOrFloat = union(enum) {
    level: Level,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

const BoundedOrFloat = union(enum) {
    integer: u16,
    float: f64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .integer = .{ .max = 100 } } };
};

const Flags = packed struct(u8) {
    low: u4,
    high: u4,
};

const FlagsOrFloat = union(enum) {
    flags: Flags,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

const SmallOrText = union(enum) {
    small: u8,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const NestedOrFloat = union(enum) {
    nested: SmallOrText,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

/// `usize` is refused beside a float variant (its pick would depend on the target), and fine beside any other kind.
const SizeOrText = union(enum) {
    count: usize,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

/// The same variants as `Num2`, tagged.
const Num2Tagged = union(enum) { integer: i64, float: f64 };

const OnlyBlob = union(enum) {
    blob: zerde.ByteString,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

const ModeOrText = union(enum) {
    mode: Mode,
    list: []const u16,
    pub const serde = .{ .union_repr = .untagged };
};

const ModeOrInt = union(enum) {
    mode: Mode,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

// ---- helpers ------------------------------------------------------------------------------------------------------

fn jsonBytes(value: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, value, .{}, format_cfg);
    return out;
}

fn expectJson(expected: []const u8, value: anytype) !void {
    var out = try jsonBytes(value, .{});
    defer out.deinit();
    try std.testing.expectEqualStrings(expected, out.written());
}

fn expectDetCbor(expected: []const u8, value: anytype) !void {
    var out = try cborBytes(value, det);
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

/// `input` reads as `expected` from JSON.
fn expectJsonRead(comptime T: type, comptime read_cfg: anytype, input: []const u8, expected: T) !void {
    const got = try readJson(T, read_cfg, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

/// `bytes` reads as `expected` from CBOR.
fn expectCborRead(comptime T: type, comptime read_cfg: anytype, bytes: []const u8, expected: T) !void {
    const got = try readCbor(T, read_cfg, bytes);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectJsonError(comptime T: type, comptime read_cfg: anytype, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, readJson(T, read_cfg, input));
}

fn expectCborError(comptime T: type, comptime read_cfg: anytype, expected: anyerror, bytes: []const u8) !void {
    try std.testing.expectError(expected, readCbor(T, read_cfg, bytes));
}

/// `value` is written and read back as JSON.
fn roundTripJson(comptime T: type, value: T) !void {
    var out = try jsonBytes(value, .{});
    defer out.deinit();
    try expectJsonRead(T, .{}, out.written(), value);
}

/// `value` is written and read back as lenient CBOR, and as deterministic CBOR (read strict).
fn roundTripCbor(comptime T: type, value: T) !void {
    {
        var out = try cborBytes(value, .{});
        defer out.deinit();
        try expectCborRead(T, .{}, out.written(), value);
    }
    {
        var out = try cborBytes(value, det);
        defer out.deinit();
        try expectCborRead(T, strict, out.written(), value);
    }
}

fn roundTrip(comptime T: type, value: T) !void {
    try roundTripJson(T, value);
    try roundTripCbor(T, value);
}

// ---- a round trip for every variant ----------------------------------------------------------------------------

test "every variant of an untagged union round-trips in JSON, CBOR and deterministic CBOR" {
    const scalars = [_]Scalar{ .none, .{ .boolean = true }, .{ .integer = -7 }, .{ .float = 2.5 }, .{ .text = "hi" } };
    for (scalars) |scalar| try roundTrip(Scalar, scalar);
    const none: Scalar = .none;
    try expectJson("null", none);
    try expectJson("true", Scalar{ .boolean = true });
    try expectJson("-7", Scalar{ .integer = -7 });
    try expectJson("2.5", Scalar{ .float = 2.5 });
    try expectJson("\"hi\"", Scalar{ .text = "hi" });
    try expectDetCbor(&.{0xf6}, none);
    try expectDetCbor(&.{0xf5}, Scalar{ .boolean = true });
    try expectDetCbor(&.{0x26}, Scalar{ .integer = -7 });
    try expectDetCbor(&.{ 0xf9, 0x41, 0x00 }, Scalar{ .float = 2.5 });
    try expectDetCbor(&.{ 0x62, 'h', 'i' }, Scalar{ .text = "hi" });

    const list: Item = .{ .list = &.{ .{ .integer = 1 }, .{ .text = "a" }, .none } };
    try roundTrip(Item, list);
    try expectJson("[1,\"a\",null]", list);

    const member_entries = [_]zerde.SortedMap(Member).Entry{
        .{ .key = "a", .value = .{ .scalar = .{ .float = 1.5 } } },
        .{ .key = "b", .value = .{ .list = &.{ .{ .boolean = false }, .{ .integer = 2 } } } },
    };
    const object: Item = .{ .object = .{ .entries = &member_entries } };
    try roundTrip(Item, object);
    try expectJson("{\"a\":1.5,\"b\":[false,2]}", object);

    const entries = [_]Items.Entry{
        .{ .key = "n", .value = .{ .scalar = .{ .integer = 3 } } },
        .{ .key = "dims", .value = object },
        .{ .key = "tags", .value = list },
    };
    try roundTrip(Items, .{ .entries = &entries });
}

test "a typed read of a JSON document into a sorted map of items, then a deterministic CBOR write" {
    const input = "{\"rank\": 3, \"tags\": [\"a\"], \"dims\": {\"w\": 1.5}}";
    const got = try readJson(Items, .{}, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqual(@as(usize, 3), got.entries.len);
    try std.testing.expectEqualStrings("dims", got.entries[0].key);
    try std.testing.expectEqualStrings("w", got.entries[0].value.object.entries[0].key);
    try std.testing.expectEqual(@as(f64, 1.5), got.entries[0].value.object.entries[0].value.scalar.float);
    try std.testing.expectEqual(@as(i64, 3), got.entries[1].value.scalar.integer);
    try std.testing.expectEqualStrings("a", got.entries[2].value.list[0].text);

    var out = try cborBytes(got, det);
    defer out.deinit();
    const expected = [_]u8{
        0xa3,
        0x64,
        'd',
        'i',
        'm',
        's',
        0xa1,
        0x61,
        'w',
        0xf9,
        0x3e,
        0x00,
        0x64,
        'r',
        'a',
        'n',
        'k',
        0x03,
        0x64,
        't',
        'a',
        'g',
        's',
        0x81,
        0x61,
        'a',
    };
    try std.testing.expectEqualSlices(u8, &expected, out.written());

    const back = try readCbor(Items, strict, out.written());
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(got, back);
}

// ---- numbers: JSON ----------------------------------------------------------------------------------------------

test "a JSON number goes to the variant of its token: a fraction or an exponent is a float" {
    const both = .{
        .{ "2", Num2{ .integer = 2 } },
        .{ "2.0", Num2{ .float = 2.0 } },
        .{ "1.5", Num2{ .float = 1.5 } },
        .{ "1e2", Num2{ .float = 100.0 } },
        .{ "1E2", Num2{ .float = 100.0 } },
        .{ "12300e-2", Num2{ .float = 123.0 } },
        .{ "-0", Num2{ .integer = 0 } },
        .{ "9223372036854775807", Num2{ .integer = std.math.maxInt(i64) } },
        .{ "-9223372036854775808", Num2{ .integer = std.math.minInt(i64) } },
    };
    inline for (both) |case| try expectJsonRead(Num2, .{}, case[0], case[1]);

    const negative_zero = try readJson(Num2, .{}, "-0.0");
    try std.testing.expect(negative_zero == .float and negative_zero.float == 0 and std.math.signbit(negative_zero.float));

    // An integer token that the integer variant's type cannot hold goes to the float variant, rounded as a float is.
    try expectJsonRead(Num2, .{}, "9223372036854775808", .{ .float = 9223372036854775808.0 });
    try expectJsonRead(Num2, .{}, "-9223372036854775809", .{ .float = -9223372036854775808.0 });
    try expectJsonRead(Num2, .{}, "100000000000000000000", .{ .float = 1e20 });
    try expectJsonError(Num2, .{}, error.FloatOutOfRange, "1e999");
    const huge: [401]u8 = comptime blk: {
        var digits: [401]u8 = @splat('0');
        digits[0] = '1';
        break :blk digits;
    };
    try expectJsonError(Num2, .{}, error.FloatOutOfRange, &huge);
}

test "an integer token that the integer variant's type cannot hold goes to the float variant, whatever the type" {
    try expectJsonRead(U8OrFloat, .{}, "255", .{ .integer = 255 });
    try expectJsonRead(U8OrFloat, .{}, "300", .{ .float = 300.0 });
    try expectJsonRead(U8OrFloat, .{}, "-1", .{ .float = -1.0 });
    try expectJsonRead(U8OrFloat, .{}, "3.0", .{ .float = 3.0 });
    try expectJsonRead(U32OrFloat, .{}, "-1", .{ .float = -1.0 });
    try expectJsonRead(U32OrFloat, .{}, "4294967295", .{ .integer = 4294967295 });
    try expectJsonRead(U32OrFloat, .{}, "4294967296", .{ .float = 4294967296.0 });
    try expectCborRead(U8OrFloat, .{}, &.{ 0x19, 0x01, 0x2c }, .{ .float = 300.0 });
    try expectCborRead(U8OrFloat, strict, &.{0x20}, .{ .float = -1.0 });
    try expectCborRead(U8OrFloat, strict, &.{ 0x18, 0xff }, .{ .integer = 255 });
    try expectCborRead(Num2, .{}, &.{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = 18446744073709551615.0 });
    try expectCborRead(Num2, strict, &.{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = -18446744073709551616.0 });
    // A packed struct is read through its backing integer, a nested untagged union through its own integer variant.
    try expectJsonRead(FlagsOrFloat, .{}, "300", .{ .float = 300.0 });
    try expectJsonRead(FlagsOrFloat, .{}, "255", .{ .flags = .{ .low = 15, .high = 15 } });
    try expectJsonRead(NestedOrFloat, .{}, "300", .{ .float = 300.0 });
    try expectJsonRead(NestedOrFloat, .{}, "255", .{ .nested = .{ .small = 255 } });
    try expectJsonRead(NestedOrFloat, .{}, "\"t\"", .{ .nested = .{ .text = "t" } });
    try expectJsonRead(SizeOrText, .{}, "255", .{ .count = 255 });
    // The pick looks at the range of the variant's type alone: an enum, or a bound, still refuses what is not valid for it.
    try expectJsonError(EnumOrFloat, .{}, error.InvalidEnumTag, "2");
    try expectJsonRead(EnumOrFloat, .{}, "1", .{ .level = .low });
    try expectJsonError(BoundedOrFloat, .{}, error.ValueOutOfRange, "200");
    try expectJsonRead(BoundedOrFloat, .{}, "100", .{ .integer = 100 });
    try expectJsonError(BoundedOrFloat, .{}, error.ValueOutOfRange, "300");
    try expectJsonRead(BoundedOrFloat, .{}, "70000", .{ .float = 70000.0 });
}

test "a union with one number variant gives it every number, which reads it as a field of its type does" {
    // Integer only: a JSON number takes the integer field's rule, which accepts a whole number by its digits.
    try expectJsonRead(IntOnly, .{}, "2", .{ .integer = 2 });
    try expectJsonRead(IntOnly, .{}, "2.0", .{ .integer = 2 });
    try expectJsonRead(IntOnly, .{}, "1e2", .{ .integer = 100 });
    try expectJsonError(IntOnly, .{}, error.UnexpectedType, "1.5");
    try expectJsonError(IntOnly, .{}, error.IntegerOverflow, "1e30");
    // Float only: an integer token is widened, as a float field widens it.
    try expectJsonRead(FloatOnly, .{}, "3", .{ .float = 3.0 });
    try expectJsonRead(FloatOnly, .{}, "3.5", .{ .float = 3.5 });
    try expectJsonRead(FloatOnly, .{}, "\"t\"", .{ .text = "t" });
}

// ---- numbers: CBOR ----------------------------------------------------------------------------------------------

test "a CBOR number goes to the variant of its head: major type 7 is a float" {
    inline for (.{ .{}, strict }) |read_cfg| {
        try expectCborRead(Num2, read_cfg, &.{0x02}, .{ .integer = 2 });
        try expectCborRead(Num2, read_cfg, &.{0x20}, .{ .integer = -1 });
        try expectCborRead(Num2, read_cfg, &.{ 0xf9, 0x40, 0x00 }, .{ .float = 2.0 });
        // A float where only an integer variant is, and the reverse.
        try expectCborError(IntOnly, read_cfg, error.UnexpectedType, &.{ 0xf9, 0x40, 0x00 });
        try expectCborRead(FloatOnly, read_cfg, &.{0x02}, .{ .float = 2.0 });
    }
    const negative_zero = try readCbor(Num2, strict, &.{ 0xf9, 0x80, 0x00 });
    try std.testing.expect(negative_zero == .float and std.math.signbit(negative_zero.float));
    const nan = try readCbor(Num2, strict, &.{ 0xf9, 0x7e, 0x00 });
    try std.testing.expect(nan == .float and std.math.isNan(nan.float));

    // A float in a wider head is the same float in a lenient read and a deterministic-encoding error in a strict one.
    const double = [_]u8{ 0xfb, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try expectCborRead(Num2, .{}, &double, .{ .float = 2.0 });
    try expectCborError(Num2, strict, error.NonDeterministicEncoding, &double);

    try expectCborError(Num2, .{ .refuse_non_finite = true }, error.NonFiniteFloat, &.{ 0xf9, 0x7e, 0x00 });
    try expectCborError(Num2, .{ .refuse_negative_zero = true }, error.NegativeZero, &.{ 0xf9, 0x80, 0x00 });
}

// ---- what a float variant writes --------------------------------------------------------------------------------

test "a float variant writes a float token: JSON gets a point, and every other float write is as it was" {
    try expectJson("2.0", Num2{ .float = 2.0 });
    try expectJson("-0.0", Num2{ .float = -0.0 });
    try expectJson("100000000000000000000.0", Num2{ .float = 1e20 });
    try expectJson("1e+21", Num2{ .float = 1e21 });
    try expectJson("1.5", Num2{ .float = 1.5 });
    try expectJson("5e-324", Num2{ .float = 5e-324 });
    try expectJson("16777216.0", Scalar{ .float = 16777216.0 });
    try expectJson("2", Num2{ .integer = 2 });
    // The float of a plain field, an element or a tagged variant is written as it always was.
    try expectJson("[2,-0]", [_]f64{ 2.0, -0.0 });
    try expectJson("{\"float\":2}", Num2Tagged{ .float = 2.0 });
    try std.testing.expectError(error.NonFiniteFloat, jsonBytes(Num2{ .float = std.math.nan(f64) }, .{}));
}

test "a deterministic CBOR write of an untagged union keeps an integer and a float apart" {
    try expectDetCbor(&.{0x02}, Num2{ .integer = 2 });
    try expectDetCbor(&.{ 0xf9, 0x40, 0x00 }, Num2{ .float = 2.0 });
    try expectDetCbor(&.{ 0xf9, 0x80, 0x00 }, Num2{ .float = -0.0 });
}

test "infinity is refused by a JSON float variant as by any JSON float" {
    try std.testing.expectError(error.NonFiniteFloat, jsonBytes(Num2{ .float = std.math.inf(f64) }, .{}));
}

// ---- kinds survive a transcode ----------------------------------------------------------------------------------

test "JSON to CBOR to JSON through an untagged union keeps the kind, and a second pass is the first" {
    const cases = [_][2][]const u8{
        .{ "2", "2" },
        .{ "2.0", "2.0" },
        .{ "1.5", "1.5" },
        .{ "-0", "0" },
        .{ "-0.0", "-0.0" },
        .{ "1e2", "100.0" },
    };
    for (cases) |case| {
        const first = try readJson(Num2, .{}, case[0]);
        var cbor_bytes = try cborBytes(first, det);
        defer cbor_bytes.deinit();
        const second = try readCbor(Num2, strict, cbor_bytes.written());
        try std.testing.expectEqual(std.meta.activeTag(first), std.meta.activeTag(second));
        var json_bytes = try jsonBytes(second, .{});
        defer json_bytes.deinit();
        try std.testing.expectEqualStrings(case[1], json_bytes.written());
        // The second pass reads the text the first wrote, and writes it again.
        const third = try readJson(Num2, .{}, json_bytes.written());
        var again = try jsonBytes(third, .{});
        defer again.deinit();
        try std.testing.expectEqualStrings(json_bytes.written(), again.written());
    }
}

// ---- text and bytes ---------------------------------------------------------------------------------------------

test "in CBOR a text string and a byte string are two kinds" {
    const text: TextOrBlob = .{ .text = "abc" };
    const blob: TextOrBlob = .{ .blob = .{ .bytes = "abc" } };
    try expectDetCbor(&.{ 0x63, 'a', 'b', 'c' }, text);
    try expectDetCbor(&.{ 0x43, 'a', 'b', 'c' }, blob);
    try roundTripCbor(TextOrBlob, text);
    try roundTripCbor(TextOrBlob, blob);
    try expectCborError(IntOnly, .{}, error.UnexpectedType, &.{ 0x43, 'a', 'b', 'c' });
    const only_blob = try readCbor(OnlyBlob, .{}, &.{ 0x43, 'a', 'b', 'c' });
    defer zerde.free(allocator, only_blob);
    try std.testing.expectEqualStrings("abc", only_blob.blob.bytes);
    try expectCborError(OnlyBlob, .{}, error.UnexpectedType, &.{ 0x63, 'a', 'b', 'c' });
}

test "in JSON a byte string is a string, decoded as the bytes encoding says" {
    const string = try zerde.parseSliceWith(zerde.json, OnlyBlob, allocator, "\"abc\"", .{ .bytes = .string }, .{});
    defer zerde.free(allocator, string);
    try std.testing.expectEqualStrings("abc", string.blob.bytes);
    const number = try zerde.parseSliceWith(zerde.json, OnlyBlob, allocator, "7", .{ .bytes = .string }, .{});
    try std.testing.expectEqual(@as(i64, 7), number.number);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, OnlyBlob{ .blob = .{ .bytes = "hi" } }, .{ .bytes = .base64 }, .{});
    try std.testing.expectEqualStrings("\"aGk=\"", out.written());
    const decoded = try zerde.parseSliceWith(zerde.json, OnlyBlob, allocator, out.written(), .{ .bytes = .base64 }, .{});
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("hi", decoded.blob.bytes);
}

// ---- null -------------------------------------------------------------------------------------------------------

test "a variant without a payload takes null, and a union without one refuses it" {
    try expectJsonRead(Scalar, .{}, "null", .none);
    try expectCborRead(Scalar, .{}, &.{0xf6}, .none);
    try expectJsonError(Num2, .{}, error.UnexpectedType, "null");
    try expectCborError(Num2, .{}, error.UnexpectedType, &.{0xf6});
}

// ---- a value no variant takes, and diagnostics --------------------------------------------------------------------

fn expectMismatch(comptime Format: type, comptime T: type, input: []const u8, expected: KindSet, found: zerde.DiagnosticKind) !zerde.Diagnostic {
    var diagnostic: zerde.Diagnostic = .{};
    const result = zerde.parseSliceWithDiagnostics(Format, T, allocator, input, &diagnostic, .{}, .{});
    if (result) |value| {
        zerde.free(allocator, value);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.UnexpectedType, err);
    try std.testing.expect(diagnostic.detail == .type_mismatch);
    try std.testing.expect(expected.eql(diagnostic.detail.type_mismatch.expected));
    try std.testing.expectEqual(found, diagnostic.detail.type_mismatch.found);
    return diagnostic;
}

test "a value no variant takes names the kinds the union takes and the kind that was found" {
    const scalar_kinds = kinds(&.{ .null, .bool, .integer, .float, .string });
    _ = try expectMismatch(zerde.json, Scalar, "[1]", scalar_kinds, .array);
    _ = try expectMismatch(zerde.json, Scalar, "{}", scalar_kinds, .object);
    _ = try expectMismatch(zerde.cbor, Scalar, &.{ 0x41, 0x00 }, scalar_kinds, .bytes);
    // A float variant takes an integer token too.
    _ = try expectMismatch(zerde.json, FloatOnly, "true", kinds(&.{ .float, .integer, .string }), .bool);
    _ = try expectMismatch(zerde.json, Num2, "\"s\"", kinds(&.{ .integer, .float }), .string);
    // A name-form enum takes a string only, and a union with no other number variant refuses an integer token.
    _ = try expectMismatch(zerde.json, ModeOrText, "3", kinds(&.{ .string, .array }), .integer);
}

test "a dispatched payload that refuses its token reports the union's kinds, not its own" {
    const wanted = kinds(&.{ .integer, .string });
    _ = try expectMismatch(zerde.json, IntOnly, "2.5", wanted, .float);
    _ = try expectMismatch(zerde.cbor, IntOnly, &.{ 0xf9, 0x40, 0x00 }, wanted, .float);
    // Inside a list and a map the segments of the containers are there, and the union adds none.
    const inner = try expectMismatch(zerde.json, []const IntOnly, "[1, 2.5]", wanted, .float);
    try std.testing.expectEqual(@as(usize, 1), inner.path_len);
    try std.testing.expectEqual(@as(usize, 1), inner.path[0].index);
    const Doc = struct { v: IntOnly };
    const field = try expectMismatch(zerde.json, Doc, "{\"v\": 2.5}", wanted, .float);
    try std.testing.expectEqual(@as(usize, 1), field.path_len);
    try std.testing.expectEqualStrings("v", field.path[0].field);
    try std.testing.expectEqual(@as(usize, 6), field.location.offset.?);
}

test "a tagged union still reports the kinds of its payload" {
    const Tagged = union(enum) { integer: i64, text: []const u8 };
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWithDiagnostics(zerde.json, Tagged, allocator, "{\"integer\": 2.5}", &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail == .type_mismatch);
    try std.testing.expect(kinds(&.{.integer}).eql(diagnostic.detail.type_mismatch.expected));
}

test "what a payload checks that is not a kind is reported by the payload" {
    const Bounded = union(enum) {
        small: i8,
        text: []const u8,
        pub const serde = .{ .union_repr = .untagged, .fields = .{ .small = .{ .max = 10 }, .text = .{ .max_len = 3 } } };
    };
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.ValueOutOfRange, zerde.parseSliceWithDiagnostics(zerde.json, Bounded, allocator, "11", &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail == .value_out_of_range);
    try std.testing.expectEqual(@as(?i128, 10), diagnostic.detail.value_out_of_range.max);
    try expectJsonError(Bounded, .{}, error.LengthOutOfBounds, "\"abcd\"");
    try expectJsonError(Bounded, .{}, error.IntegerOverflow, "300");
    try expectJsonRead(Bounded, .{}, "\"abc\"", .{ .text = "abc" });
}

test "a wrong field inside a payload reports that field, with its path" {
    const Payload = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Either = union(enum) {
        thing: Payload,
        number: i64,
        pub const serde = .{ .union_repr = .untagged };
    };
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.InvalidNumber, zerde.parseSliceWithDiagnostics(zerde.json, Either, allocator, "{\"n\": \"x\"}", &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail == .type_mismatch);
    try std.testing.expect(kinds(&.{.integer}).eql(diagnostic.detail.type_mismatch.expected));
    try std.testing.expectEqual(zerde.DiagnosticKind.string, diagnostic.detail.type_mismatch.found);
    try std.testing.expectEqualStrings("n", diagnostic.path[0].field);
}

test "a CBOR tag is not a kind" {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.UnexpectedTag, zerde.parseSliceWithDiagnostics(zerde.cbor, Scalar, allocator, &.{ 0xc1, 0x00 }, &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail == .type_mismatch);
    try std.testing.expectEqual(zerde.DiagnosticKind.tag, diagnostic.detail.type_mismatch.found);
    // Self-described CBOR (55799) is read through in a lenient read and refused, as any tag is, in a strict one.
    const described = [_]u8{ 0xd9, 0xd9, 0xf7, 0x02 };
    try expectCborRead(Num2, .{}, &described, .{ .integer = 2 });
    try expectCborError(Num2, strict, error.UnexpectedTag, &described);
}

// ---- the payload's own rules ------------------------------------------------------------------------------------

test "the rules of a payload hold in an untagged union" {
    // Strict CBOR: definite lengths, keys in order, no repeats.
    try expectCborError(Item, strict, error.NonDeterministicEncoding, &.{ 0x9f, 0x01, 0xff });
    try expectCborError(Items, strict, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 });
    try expectCborError(Items, strict, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectCborError(Items, .{}, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectJsonError(Items, .{}, error.DuplicateField, "{\"a\":1,\"a\":2}");
    // Entries in any order are sorted on a lenient read.
    const got = try readJson(Items, .{}, "{\"b\":1,\"a\":2}");
    defer zerde.free(allocator, got);
    try std.testing.expectEqualStrings("a", got.entries[0].key);
    // Text is checked as UTF-8.
    try expectCborError(Scalar, .{}, error.InvalidUtf8, &.{ 0x61, 0xff });
    // An aliased parse borrows the text.
    const input = "\"borrowed\"";
    const aliased = try zerde.json.parseSliceAliasedWith(Scalar, allocator, input, .{}, .{});
    try std.testing.expect(@intFromPtr(aliased.text.ptr) >= @intFromPtr(input.ptr) and @intFromPtr(aliased.text.ptr) < @intFromPtr(input.ptr) + input.len);
}

// ---- the tagged form and what a name-form enum takes ---------------------------------------------------------------

test "a union without union_repr is written and read as it always was" {
    try expectJson("{\"integer\":3}", Num2Tagged{ .integer = 3 });
    const Explicit = union(enum) {
        integer: i64,
        pub const serde = .{ .union_repr = .external };
    };
    try expectJson("{\"integer\":3}", Explicit{ .integer = 3 });
    try expectDetCbor(&.{ 0xa1, 0x67, 'i', 'n', 't', 'e', 'g', 'e', 'r', 0x03 }, Num2Tagged{ .integer = 3 });
    try expectJsonRead(Num2Tagged, .{}, "{\"float\": 2}", .{ .float = 2.0 });
}

test "a name-form enum takes a string only, and an integer token goes to the integer variant" {
    try expectJsonRead(ModeOrText, .{}, "\"slow\"", .{ .mode = .slow });
    try expectJsonRead(ModeOrText, .{}, "[1]", .{ .list = &.{1} });
    // An enum read by itself takes a number; in a union the number is not its kind.
    try expectJsonError(ModeOrText, .{}, error.UnexpectedType, "1");
    try expectJsonError(ModeOrInt, .{}, error.InvalidEnumTag, "\"nope\"");
    try expectJsonRead(ModeOrInt, .{}, "1", .{ .number = 1 });
    try expectJsonRead(ModeOrInt, .{}, "\"fast\"", .{ .mode = .fast });
}

// ---- reflection ------------------------------------------------------------------------------------------------

const Tagged2 = union(enum) { idle: void, busy: i64 };

const Keyed = union(enum) {
    idle: void,
    busy: i64,
    pub const serde = .{ .fields = .{ .idle = .{ .key = 4 } } };
};

const HoldsTagged = union(enum) {
    state: Tagged2,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

const HoldsKeyed = union(enum) {
    keyed: Keyed,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "a tagged union as a payload takes the kinds it is written in" {
    const held = comptime zerde.reflect.variantKinds(zerde.cbor, HoldsTagged, .{});
    try std.testing.expect(held[0].eql(kinds(&.{ .string, .object })));
    const keyed = comptime zerde.reflect.variantKinds(zerde.cbor, HoldsKeyed, .{});
    try std.testing.expect(keyed[0].eql(kinds(&.{ .integer, .object })));
    try expectJsonRead(HoldsTagged, .{}, "\"idle\"", .{ .state = .idle });
    try expectJsonRead(HoldsTagged, .{}, "{\"busy\": 2}", .{ .state = .{ .busy = 2 } });
    try expectJsonRead(HoldsTagged, .{}, "5", .{ .number = 5 });
    try expectCborRead(HoldsKeyed, .{}, &.{0x04}, .{ .keyed = .idle });
}

test "reflection tells an untagged union and what each variant takes" {
    try std.testing.expectEqual(zerde.reflect.unionRepr(Scalar), .untagged);
    try std.testing.expectEqual(zerde.reflect.unionRepr(Num2Tagged), .external);
    const scalar_kinds = comptime zerde.reflect.variantKinds(zerde.cbor, Scalar, .{});
    try std.testing.expectEqual(@as(usize, 5), scalar_kinds.len);
    try std.testing.expect(scalar_kinds[0].eql(kinds(&.{.null})));
    try std.testing.expect(scalar_kinds[3].eql(kinds(&.{.float})));
    const item_kinds = comptime zerde.reflect.variantKinds(zerde.cbor, Item, .{});
    try std.testing.expect(item_kinds[0].eql(kinds(&.{ .null, .bool, .integer, .float, .string })));
    try std.testing.expect(item_kinds[1].eql(kinds(&.{.array})));
    try std.testing.expect(item_kinds[2].eql(kinds(&.{.object})));
    const text_kinds = comptime zerde.reflect.variantKinds(zerde.cbor, TextOrBlob, .{});
    try std.testing.expect(text_kinds[0].eql(kinds(&.{.string})));
    try std.testing.expect(text_kinds[1].eql(kinds(&.{.bytes})));
}

// ---- a differential test against zerde.Value ---------------------------------------------------------------------

//
// `zerde.Value` takes any shape, so it says what the input is, not what a type takes. A generator draws a tree, a printer
// writes it as JSON and as CBOR (floats with a point, so the kind is in the text), `Value` confirms the printer, `accepts` says
// from the type and the tree alone, as the rules of this feature are written, whether a read of it must succeed, and the read
// must agree. A value that was read is written back, and `Value` must read the text as the tree it began as.
const Tree = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    array: []const Tree,
    object: []const Pair,

    const Pair = struct { key: []const u8, value: Tree };
};

// In the order of a `SortedMap`: shorter keys first, then bytewise.
const key_pool = [_][]const u8{ "a", "b", "w", "dims", "rank", "tags" };

const text_pool = [_][]const u8{ "", "a", "hello", "snow \u{2603}" };

const float_pool = [_]f64{ 0.0, -0.0, 1.5, 2.0, -3.25, 1e20, 1e-7, 123456.789 };

const int_pool = [_]i64{ 0, 1, -1, 7, 255, 65536, std.math.maxInt(i64), std.math.minInt(i64) };

fn genTree(random: std.Random, arena: std.mem.Allocator, depth: usize) !Tree {
    const options: usize = if (depth == 0) 5 else 7;
    switch (random.uintLessThan(usize, options)) {
        0 => return .null,
        1 => return .{ .boolean = random.boolean() },
        2 => return .{ .integer = int_pool[random.uintLessThan(usize, int_pool.len)] },
        3 => return .{ .float = float_pool[random.uintLessThan(usize, float_pool.len)] },
        4 => return .{ .text = text_pool[random.uintLessThan(usize, text_pool.len)] },
        5 => {
            const items = try arena.alloc(Tree, random.uintLessThan(usize, 4));
            for (items) |*item| item.* = try genTree(random, arena, depth - 1);
            return .{ .array = items };
        },
        else => {
            var members: std.ArrayList(Tree.Pair) = .empty;
            for (key_pool) |key| {
                if (members.items.len < 3 and random.boolean()) {
                    try members.append(arena, .{ .key = key, .value = try genTree(random, arena, depth - 1) });
                }
            }
            return .{ .object = try members.toOwnedSlice(arena) };
        },
    }
}

fn printJson(tree: Tree, w: *std.Io.Writer) !void {
    switch (tree) {
        .null => try w.writeAll("null"),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| {
            var buffer: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "{d}", .{f});
            try w.writeAll(text);
            if (std.mem.indexOfAny(u8, text, ".e") == null) try w.writeAll(".0");
        },
        .text => |s| try w.print("\"{s}\"", .{s}),
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try printJson(item, w);
            }
            try w.writeByte(']');
        },
        .object => |members| {
            try w.writeByte('{');
            for (members, 0..) |member, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("\"{s}\":", .{member.key});
                try printJson(member.value, w);
            }
            try w.writeByte('}');
        },
    }
}

fn printHead(w: *std.Io.Writer, major: u8, n: u64) !void {
    var buffer: [9]u8 = undefined;
    try w.writeAll(buffer[0..zerde.cbor.writeHead(&buffer, major, n)]);
}

fn printCbor(tree: Tree, w: *std.Io.Writer) !void {
    switch (tree) {
        .null => try w.writeByte(0xf6),
        .boolean => |b| try w.writeByte(if (b) 0xf5 else 0xf4),
        .integer => |n| if (n >= 0) try printHead(w, 0, @intCast(n)) else try printHead(w, 1, @intCast(-1 - n)),
        .float => |f| {
            try w.writeByte(0xfb);
            try w.writeInt(u64, @bitCast(f), .big);
        },
        .text => |s| {
            try printHead(w, 3, s.len);
            try w.writeAll(s);
        },
        .array => |items| {
            try printHead(w, 4, items.len);
            for (items) |item| try printCbor(item, w);
        },
        .object => |members| {
            try printHead(w, 5, members.len);
            for (members) |member| {
                try printHead(w, 3, member.key.len);
                try w.writeAll(member.key);
                try printCbor(member.value, w);
            }
        },
    }
}

fn valueMatches(v: zerde.Value, tree: Tree) bool {
    switch (tree) {
        .null => return v == .null,
        .boolean => |b| return v == .bool and v.bool == b,
        .integer => |n| return v == .integer and v.integer == n,
        .float => |f| return v == .float and @as(u64, @bitCast(v.float)) == @as(u64, @bitCast(f)),
        .text => |s| return v == .string and std.mem.eql(u8, v.string.bytes, s),
        .array => |items| {
            if (v != .array or v.array.len != items.len) return false;
            for (v.array, items) |got, want| if (!valueMatches(got, want)) return false;
            return true;
        },
        .object => |members| {
            if (v != .object or v.object.len != members.len) return false;
            for (v.object, members) |got, want| {
                if (!std.mem.eql(u8, got.key.bytes, want.key) or !valueMatches(got.value, want.value)) return false;
            }
            return true;
        },
    }
}

const TreeTag = std.meta.Tag(Tree);

/// Whether a value of type `P` takes values of the kind `tag`.
fn takes(comptime P: type, tag: TreeTag) bool {
    switch (@typeInfo(P)) {
        .void => return tag == .null,
        .bool => return tag == .boolean,
        .int => return tag == .integer,
        .float => return tag == .float,
        .pointer => |p| return if (p.child == u8) tag == .text else tag == .array,
        .@"struct" => return tag == .object,
        .@"union" => |u| {
            inline for (u.field_types) |Variant| if (takes(Variant, tag)) return true;
            return false;
        },
        else => return false,
    }
}

/// Whether integer `n` fits the type that variant payload `P` is read through (an integer's own type; anything else is not
/// limited by its range here).
fn fitsVariant(comptime P: type, n: i64) bool {
    return switch (@typeInfo(P)) {
        .int => std.math.cast(P, n) != null,
        else => true,
    };
}

/// The variant of union `U` that `tree` goes to: the one that takes its kind. A number goes by its token: an integer to the
/// integer variant when the variant's type holds it, else to the float variant, and a float to the float variant; with one
/// number variant, to it.
fn variantOf(comptime U: type, tree: Tree) ?usize {
    const fields = @typeInfo(U).@"union".field_types;
    const tag: TreeTag = tree;
    var integer_variant: ?usize = null;
    var float_variant: ?usize = null;
    inline for (fields, 0..) |Variant, i| {
        if (integer_variant == null and takes(Variant, .integer)) integer_variant = i;
        if (float_variant == null and takes(Variant, .float)) float_variant = i;
    }
    switch (tag) {
        .integer => {
            if (integer_variant != null and float_variant != null and integer_variant.? != float_variant.?) {
                inline for (fields, 0..) |Variant, i| {
                    if (i == integer_variant.?) return if (fitsVariant(Variant, tree.integer)) integer_variant else float_variant;
                }
            }
            return integer_variant orelse float_variant;
        },
        .float => return float_variant orelse integer_variant,
        else => {
            inline for (fields, 0..) |Variant, i| if (takes(Variant, tag)) return i;
            return null;
        },
    }
}

/// Whether a read of `tree` as a `T` succeeds, by the rules of this feature and nothing of its code. `json` says that an
/// integer field takes a float of the tree whose value is whole and in range, as JSON does and CBOR does not. A null for a list
/// or a sorted map is read as empty, which `emptied` notes, since a write then gives the empty one.
fn accepts(comptime T: type, comptime json: bool, tree: Tree, emptied: *bool) bool {
    switch (@typeInfo(T)) {
        .void => return tree == .null,
        .bool => return tree == .boolean,
        .int => {
            if (tree == .integer) return fitsVariant(T, tree.integer);
            if (json and tree == .float) {
                const f = tree.float;
                return f == @floor(f) and f >= -9223372036854775808.0 and f < 9223372036854775808.0 and fitsVariant(T, @intFromFloat(f));
            }
            return false;
        },
        .float => return tree == .float or tree == .integer,
        .pointer => |p| {
            if (p.child == u8) return tree == .text;
            if (tree == .null) {
                emptied.* = true;
                return true;
            }
            if (tree != .array) return false;
            for (tree.array) |item| if (!accepts(p.child, json, item, emptied)) return false;
            return true;
        },
        .@"struct" => {
            if (tree == .null) {
                emptied.* = true;
                return true;
            }
            if (tree != .object) return false;
            for (tree.object) |member| if (!accepts(T.Value, json, member.value, emptied)) return false;
            return true;
        },
        .@"union" => |u| {
            const index = variantOf(T, tree) orelse return false;
            inline for (u.field_types, 0..) |Variant, i| if (i == index) return accepts(Variant, json, tree, emptied);
            return false;
        },
        else => return false,
    }
}

/// `writes_back` is false where a read widens an integer to a float, which a write then gives as the float it is.
fn differentialOnce(comptime T: type, comptime Format: type, comptime writes_back: bool, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const tree = try genTree(prng.random(), arena_state.allocator(), 3);

    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    if (Format == zerde.json) try printJson(tree, &input.writer) else try printCbor(tree, &input.writer);
    {
        var parsed = try zerde.value.parseSlice(Format, allocator, input.written());
        defer parsed.deinit(allocator);
        try std.testing.expect(valueMatches(parsed, tree));
    }

    const result = zerde.parseSlice(Format, T, allocator, input.written());
    var emptied = false;
    if (accepts(T, Format == zerde.json, tree, &emptied)) {
        const read = try result;
        defer zerde.free(allocator, read);
        if (!writes_back or emptied) return;
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        try zerde.serialize(Format, &output.writer, read);
        var again = try zerde.value.parseSlice(Format, allocator, output.written());
        defer again.deinit(allocator);
        try std.testing.expect(valueMatches(again, tree));
    } else if (result) |read| {
        zerde.free(allocator, read);
        return error.TestExpectedError;
    } else |_| {}
}

fn differentialAll(seed: u64) !void {
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        try differentialOnce(Scalar, Format, true, seed);
        try differentialOnce(Item, Format, true, seed);
        try differentialOnce(Items, Format, true, seed);
        try differentialOnce(Json, Format, true, seed);
        try differentialOnce(Num2, Format, true, seed);
        // A whole float that an integer-only JSON union reads as the integer is written back as an integer.
        try differentialOnce(IntOnly, Format, Format != zerde.json, seed);
        try differentialOnce(FloatOnly, Format, false, seed);
        try differentialOnce(U8OrFloat, Format, false, seed);
    }
}

test "a read agrees with the rules of the feature for trees of every shape, and writes the tree back" {
    for (0..300) |seed| try differentialAll(seed);
}

fn fuzzDifferential(_: void, smith: *std.testing.Smith) !void {
    var buffer: [16]u8 = undefined;
    const len = smith.slice(&buffer);
    try differentialAll(std.hash.Wyhash.hash(0, buffer[0..len]));
}

test "fuzz: a read agrees with the rules of the feature" {
    try std.testing.fuzz({}, fuzzDifferential, .{});
}
