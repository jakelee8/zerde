//! Untagged unions (`serde.union_repr = .untagged`): the variant is chosen by the kind of the value in the input, and the
//! write puts out the payload alone. CBOR and JSON, the whole-input read, the resumable read and write, `wire`, diagnostics.

const std = @import("std");
const zerde = @import("zerde");

const allocator = std.testing.allocator;
const wire = zerde.wire;

const KindSet = std.EnumSet(zerde.DiagnosticKind);

fn kinds(comptime list: []const zerde.DiagnosticKind) KindSet {
    return KindSet.initMany(list);
}

// ---- the types ----------------------------------------------------------------------------------------------------

const Num2 = union(enum) {
    integer: i64,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

const IntOnly = union(enum) {
    integer: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const FloatOnly = union(enum) {
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const U8OrFloat = union(enum) {
    integer: u8,
    float: f64,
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

const Scalar = union(enum) {
    none: void,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const Member = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    pub const serde = .{ .union_repr = .untagged };
};

const Item = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    object: zerde.SortedMap(Member),
    pub const serde = .{ .union_repr = .untagged };
};

const Items = zerde.SortedMap(Item);

const Json = union(enum) {
    none: void,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    array: []const Json,
    object: zerde.SortedMap(Json),
    pub const serde = .{ .union_repr = .untagged };
};

/// The same variants as `Num2`, tagged.
const Num2Tagged = union(enum) { integer: i64, float: f64 };

const TextOrBlob = union(enum) {
    text: []const u8,
    blob: zerde.ByteString,
    pub const serde = .{ .union_repr = .untagged };
};

const OnlyBlob = union(enum) {
    blob: zerde.ByteString,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

const Mode = enum { fast, slow };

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

fn cborBytes(value: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, format_cfg);
    return out;
}

const det = .{ .deterministic = true };
const strict = .{ .mode = zerde.cbor.Mode.strict };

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

fn readJson(comptime T: type, comptime read_cfg: anytype, input: []const u8) !T {
    return zerde.parseSliceWith(zerde.json, T, allocator, input, .{}, read_cfg);
}

fn readCbor(comptime T: type, comptime read_cfg: anytype, input: []const u8) !T {
    return zerde.cbor.parseSliceWith(T, allocator, input, .{}, read_cfg);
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

// ---- 1. a round trip for every variant ----------------------------------------------------------------------------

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

// ---- 2. numbers: JSON ----------------------------------------------------------------------------------------------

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

// ---- 3. numbers: CBOR ----------------------------------------------------------------------------------------------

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

// ---- 4. what a float variant writes --------------------------------------------------------------------------------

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

// ---- 5. kinds survive a transcode ----------------------------------------------------------------------------------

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

// ---- 6. text and bytes ---------------------------------------------------------------------------------------------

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
    try expectJsonRead(OnlyBlob, .{}, "\"abc\"", .{ .blob = .{ .bytes = "abc" } });
    try expectJsonRead(OnlyBlob, .{}, "7", .{ .number = 7 });
    var out = try jsonBytes(OnlyBlob{ .blob = .{ .bytes = "hi" } }, .{ .bytes = .base64 });
    defer out.deinit();
    try std.testing.expectEqualStrings("\"aGk=\"", out.written());
    try expectJsonRead(OnlyBlob, .{ .bytes = .base64 }, "\"aGk=\"", .{ .blob = .{ .bytes = "hi" } });
}

// ---- 7. null -------------------------------------------------------------------------------------------------------

test "a variant without a payload takes null, and a union without one refuses it" {
    try expectJsonRead(Scalar, .{}, "null", .none);
    try expectCborRead(Scalar, .{}, &.{0xf6}, .none);
    try expectJsonError(Num2, .{}, error.UnexpectedType, "null");
    try expectCborError(Num2, .{}, error.UnexpectedType, &.{0xf6});
}

// ---- 8. a value no variant takes, and diagnostics --------------------------------------------------------------------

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

// ---- 9. the payload's own rules ------------------------------------------------------------------------------------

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

// ---- 10. the tagged form and what a name-form enum takes ---------------------------------------------------------------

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

// ---- 11. reflection ------------------------------------------------------------------------------------------------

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
    const held = comptime zerde.reflect.variantKinds(HoldsTagged, .{});
    try std.testing.expect(held[0].eql(kinds(&.{ .string, .object })));
    const keyed = comptime zerde.reflect.variantKinds(HoldsKeyed, .{});
    try std.testing.expect(keyed[0].eql(kinds(&.{ .integer, .object })));
    try expectJsonRead(HoldsTagged, .{}, "\"idle\"", .{ .state = .idle });
    try expectJsonRead(HoldsTagged, .{}, "{\"busy\": 2}", .{ .state = .{ .busy = 2 } });
    try expectJsonRead(HoldsTagged, .{}, "5", .{ .number = 5 });
    try expectCborRead(HoldsKeyed, .{}, &.{0x04}, .{ .keyed = .idle });
}

test "reflection tells an untagged union and what each variant takes" {
    try std.testing.expectEqual(zerde.reflect.unionRepr(Scalar), .untagged);
    try std.testing.expectEqual(zerde.reflect.unionRepr(Num2Tagged), .external);
    const scalar_kinds = comptime zerde.reflect.variantKinds(Scalar, .{});
    try std.testing.expectEqual(@as(usize, 5), scalar_kinds.len);
    try std.testing.expect(scalar_kinds[0].eql(kinds(&.{.null})));
    try std.testing.expect(scalar_kinds[3].eql(kinds(&.{.float})));
    const item_kinds = comptime zerde.reflect.variantKinds(Item, .{});
    try std.testing.expect(item_kinds[0].eql(kinds(&.{ .null, .bool, .integer, .float, .string })));
    try std.testing.expect(item_kinds[1].eql(kinds(&.{.array})));
    try std.testing.expect(item_kinds[2].eql(kinds(&.{.object})));
    const text_kinds = comptime zerde.reflect.variantKinds(TextOrBlob, .{});
    try std.testing.expect(text_kinds[0].eql(kinds(&.{.string})));
    try std.testing.expect(text_kinds[1].eql(kinds(&.{.bytes})));
}

// ---- 12. the resumable read and write ----------------------------------------------------------------------------

const chunk_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 4096 };

const Point = struct {
    label: []const u8,
    x: u32,
    pub const serde = .{ .deny_unknown_fields = true };
};

/// A struct payload is built in the union itself, so a read that came back to it with a fresh destination would lose a field.
const PointOrNumber = union(enum) {
    point: Point,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

fn deterministicBytes(comptime T: type, value: T) ![]u8 {
    var out = try cborBytes(value, det);
    return out.toOwnedSlice();
}

fn readInChunks(comptime T: type, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) !T {
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    var start: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[start..cut]);
        start = cut;
    }
    _ = try decoder.feed(input[start..]);
    return decoder.finish();
}

/// The strict CBOR of `value`, fed cut at every offset and byte by byte, reads as `value` does from the whole input.
fn expectChunked(comptime T: type, value: T) !void {
    const input = try deterministicBytes(T, value);
    defer allocator.free(input);
    const whole = try readCbor(T, chunk_read, input);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(value, whole);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        const got = try readInChunks(T, arena, input, &.{cut});
        try std.testing.expectEqualDeep(whole, got);
    }
    _ = arena_state.reset(.retain_capacity);
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expectEqualDeep(whole, try decoder.finish());
}

test "a resumable read of an untagged union is the whole read, cut anywhere" {
    const scalars = [_]Scalar{ .none, .{ .boolean = false }, .{ .integer = -1000 }, .{ .float = 1.5 }, .{ .text = "a longer text than a head" } };
    for (scalars) |scalar| try expectChunked(Scalar, scalar);
    try expectChunked(Num2, .{ .float = 2.0 });
    try expectChunked(Num2, .{ .integer = 2 });
    try expectChunked(PointOrNumber, .{ .point = .{ .label = "somewhere", .x = 300 } });
    try expectChunked(PointOrNumber, .{ .number = 5 });
    const list: Item = .{ .list = &.{ .{ .integer = 1 }, .{ .text = "abc" }, .none, .{ .float = 0.5 } } };
    try expectChunked(Item, list);
    const member_entries = [_]zerde.SortedMap(Member).Entry{
        .{ .key = "a", .value = .{ .scalar = .{ .float = 1.5 } } },
        .{ .key = "bb", .value = .{ .list = &.{ .{ .boolean = true }, .{ .integer = 2 } } } },
    };
    const entries = [_]Items.Entry{
        .{ .key = "n", .value = .{ .scalar = .{ .integer = 3 } } },
        .{ .key = "dims", .value = .{ .object = .{ .entries = &member_entries } } },
        .{ .key = "tags", .value = list },
    };
    try expectChunked(Items, .{ .entries = &entries });
}

/// `input` (strict CBOR) reads as `expected` when fed whole, cut at every offset and byte by byte.
fn expectChunkedInput(comptime T: type, input: []const u8, expected: T) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        try std.testing.expectEqualDeep(expected, try readInChunks(T, arena, input, &.{cut}));
    }
    _ = arena_state.reset(.retain_capacity);
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expectEqualDeep(expected, try decoder.finish());
}

test "a resumable read picks a number's variant by its head and its size, cut anywhere" {
    try expectChunkedInput(Num2, &.{0x02}, .{ .integer = 2 });
    try expectChunkedInput(Num2, &.{ 0xf9, 0x40, 0x00 }, .{ .float = 2.0 });
    try expectChunkedInput(Num2, &.{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = 18446744073709551615.0 });
    try expectChunkedInput(Num2, &.{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = -18446744073709551616.0 });
    try expectChunkedInput(Num2, &.{ 0x1b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .integer = std.math.maxInt(i64) });
    try expectChunkedInput(U8OrFloat, &.{ 0x19, 0x01, 0x2c }, .{ .float = 300.0 });
    try expectChunkedInput(U8OrFloat, &.{0x20}, .{ .float = -1.0 });
    try expectChunkedInput(U8OrFloat, &.{ 0x18, 0xff }, .{ .integer = 255 });
}

test "a resumable read keeps text and bytes apart, and sizes its state by the frames a union holds" {
    try expectChunked(TextOrBlob, .{ .text = "some text" });
    try expectChunked(TextOrBlob, .{ .blob = .{ .bytes = "some bytes" } });
    // An untagged union is one frame and its payload's: a struct below it is the second, and nothing is held for the steps below.
    const PointDecoder = zerde.resumable.Decoder(PointOrNumber, .{}, chunk_read);
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@FieldType(@FieldType(PointDecoder, "state"), "levels")).array.len);
}

test "a resumable read refuses what the whole strict read refuses, and a value no variant takes" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.UnexpectedType, readInChunks(IntOnly, arena, &.{ 0xf9, 0x40, 0x00 }, &.{1}));
    try std.testing.expectError(error.UnexpectedType, readInChunks(Num2, arena, &.{0xf6}, &.{}));
    try std.testing.expectError(error.UnexpectedTag, readInChunks(Num2, arena, &.{ 0xc1, 0x02 }, &.{1}));
    try std.testing.expectError(error.NonDeterministicEncoding, readInChunks(Num2, arena, &.{ 0xfb, 0x40, 0, 0, 0, 0, 0, 0, 0 }, &.{3}));
}

/// A value nested in `depth` one-element arrays, in `arena`.
fn nest(arena: std.mem.Allocator, depth: usize, innermost: Json) !Json {
    var current = innermost;
    for (0..depth) |_| {
        const items = try arena.alloc(Json, 1);
        items[0] = current;
        current = .{ .array = items };
    }
    return current;
}

test "a recursive untagged union reads to the depth the config allows, and no further" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The state holds a frame for each of the 128 arrays and each union around them, and one for the root union: 2 + 128 * 2.
    const JsonDecoder = zerde.resumable.Decoder(Json, .{}, chunk_read);
    try std.testing.expectEqual(@as(usize, 258), @typeInfo(@FieldType(@FieldType(JsonDecoder, "state"), "levels")).array.len);
    const deepest = try nest(arena, 128, .none);
    const input = try deterministicBytes(Json, deepest);
    defer allocator.free(input);
    // The resumable cursor holds a frame for each union and for each array, which is the bound `frameCount` sets.
    const got = try readInChunks(Json, arena, input, &.{ 1, 64, 127 });
    try std.testing.expectEqualDeep(deepest, got);
    const whole = try readCbor(Json, chunk_read, input);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(deepest, whole);

    // A write refuses the 129th array, so the input is the deepest one inside one more.
    const too_deep_input = try std.mem.concat(arena, u8, &.{ "\x81", input });
    try std.testing.expectError(error.CborNestingTooDeep, readInChunks(Json, arena, too_deep_input, &.{5}));
    try std.testing.expectError(error.CborNestingTooDeep, readCbor(Json, chunk_read, too_deep_input));
    // JSON reads the same nesting, and refuses one more.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendNTimes(allocator, '[', 128);
    try text.appendSlice(allocator, "null");
    try text.appendNTimes(allocator, ']', 128);
    const from_json = try readJson(Json, .{}, text.items);
    defer zerde.free(allocator, from_json);
    try std.testing.expectEqualDeep(deepest, from_json);
}

/// What a resumable write of `value` gives in windows of `window_len` bytes.
fn writeInWindows(comptime Format: type, comptime T: type, comptime format_cfg: anytype, value: T, window_len: usize) ![]u8 {
    const W = zerde.resumable.Writer(Format, T, .{}, format_cfg);
    var writer = W.init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try writer.fill(value, window);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
    }
    return out.toOwnedSlice(allocator);
}

test "a resumable write of an untagged union is the whole write, in the smallest windows" {
    const list: Item = .{ .list = &.{ .{ .integer = 1 }, .{ .float = 2.0 }, .{ .text = "text of some length" }, .none } };
    const entries = [_]Items.Entry{
        .{ .key = "n", .value = .{ .scalar = .{ .float = -0.0 } } },
        .{ .key = "tags", .value = list },
    };
    const value: Items = .{ .entries = &entries };
    inline for (.{ .{ zerde.json, .{} }, .{ zerde.cbor, det } }) |pair| {
        const Format = pair[0];
        var whole: std.Io.Writer.Allocating = .init(allocator);
        defer whole.deinit();
        try zerde.serializeWith(Format, &whole.writer, value, .{}, pair[1]);
        const W = zerde.resumable.Writer(Format, Items, .{}, pair[1]);
        for ([_]usize{ W.min_window, W.min_window + 3, 4096 }) |window_len| {
            const got = try writeInWindows(Format, Items, pair[1], value, window_len);
            defer allocator.free(got);
            try std.testing.expectEqualSlices(u8, whole.written(), got);
        }
    }
}

const LongNamesTagged = union(enum) {
    a_variant_with_a_name_that_is_long_enough_to_matter_for_the_window: i64,
    another_variant_with_a_name_that_is_long_enough_to_matter_too: []const u8,
};

const LongNamesUntagged = union(enum) {
    a_variant_with_a_name_that_is_long_enough_to_matter_for_the_window: i64,
    another_variant_with_a_name_that_is_long_enough_to_matter_too: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "an untagged union has no names, so its window and its key buffer are smaller" {
    const tagged_window = zerde.resumable.Writer(zerde.json, LongNamesTagged, .{}, .{}).min_window;
    const untagged_window = zerde.resumable.Writer(zerde.json, LongNamesUntagged, .{}, .{}).min_window;
    try std.testing.expect(untagged_window < tagged_window);
    try std.testing.expectEqual(zerde.resumable.Writer(zerde.json, i64, .{}, .{}).min_window, untagged_window);

    const TaggedDecoder = zerde.resumable.Decoder(LongNamesTagged, .{}, chunk_read);
    const UntaggedDecoder = zerde.resumable.Decoder(LongNamesUntagged, .{}, chunk_read);
    const tagged_key = @typeInfo(@FieldType(@FieldType(TaggedDecoder, "state"), "key")).array.len;
    const untagged_key = @typeInfo(@FieldType(@FieldType(UntaggedDecoder, "state"), "key")).array.len;
    try std.testing.expect(tagged_key > 0);
    try std.testing.expectEqual(@as(usize, 0), untagged_key);
}

// ---- 13. wire ----------------------------------------------------------------------------------------------------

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

const wire_read = .{ .mode = zerde.cbor.Mode.strict, .max_depth = 8, .max_items = 64, .max_string_len = 16 };

const Cell = struct {
    a: [128]u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Leaf = struct {
    cells: []const Cell,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .cells = .{ .max_len = 8 } } };
    pub fn check(self: Leaf) anyerror!void {
        _ = self;
    }
};

/// Every list is bounded by its own `max_len`, so what each level of nesting costs is in the bound and not in a shared budget.
const Ladder = union(enum) {
    leaf: u8,
    rungs: []const Ladder,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .rungs = .{ .max_len = 2 } } };
};

const checked_read = .{ .mode = zerde.cbor.Mode.strict, .max_depth = 8, .max_string_len = 128 };

const ladder_read = .{ .mode = zerde.cbor.Mode.strict, .max_depth = 8, .max_string_len = 16 };

/// A full binary tree of arrays, `depth` levels deep: two items in each array, which are the next arrays or, at the bottom, leaves.
fn ladder(arena: std.mem.Allocator, depth: usize) !Ladder {
    if (depth == 0) return .{ .leaf = 1 };
    const items = try arena.alloc(Ladder, 2);
    items[0] = try ladder(arena, depth - 1);
    items[1] = try ladder(arena, depth - 1);
    return .{ .rungs = items };
}

/// Five distinct unions in a chain, so the struct with a `check` is reachable only below four arrays: a bound that counted each union as
/// a level would not reach it within `max_depth`.
const Chain4 = union(enum) {
    leaf: Leaf,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};
const Chain3 = union(enum) {
    next: []const Chain4,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Chain2 = union(enum) {
    next: []const Chain3,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Chain1 = union(enum) {
    next: []const Chain2,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Checked = union(enum) {
    next: []const Chain1,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

const TaggedWire = union(enum) { text: []const u8, number: i64 };
const UntaggedWire = union(enum) {
    text: []const u8,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "an untagged union has the layout of the tagged one, and the same region sizes" {
    try std.testing.expectEqual(@sizeOf(wire.Wire(TaggedWire)), @sizeOf(wire.Wire(UntaggedWire)));
    try std.testing.expectEqual(wire.regionSizes(zerde.cbor, TaggedWire, .{}, wire_read), wire.regionSizes(zerde.cbor, UntaggedWire, .{}, wire_read));
    try std.testing.expectEqual(wire.maxArenaSize(zerde.cbor, TaggedWire, .{}, wire_read), wire.maxArenaSize(zerde.cbor, UntaggedWire, .{}, wire_read));
    const tagged = comptime wire.describe(TaggedWire, .{});
    const untagged = comptime wire.describe(UntaggedWire, .{});
    try std.testing.expectEqual(tagged.size, untagged.size);
    try std.testing.expectEqual(tagged.members.len, untagged.members.len);
}

test "a wire decode of the deepest value the config allows fits a region of exactly regionSizes, and encodes back" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value = try nest(arena_state.allocator(), 8, .{ .text = "x" });
    const input = try deterministicBytes(Json, value);
    defer allocator.free(input);

    const sizes = comptime wire.regionSizes(zerde.cbor, Json, .{}, wire_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, Json, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, wire_read);
    try std.testing.expect(decoded.used > 0 and decoded.used <= sizes.output);

    // The rebuild holds to the limits the read had, in an arena of exactly the bound.
    var encode_arena: [wire.encodeArenaSize(zerde.cbor, Json, .{}, wire_read)]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&encode_arena);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Json, &fixed, region.memory(), decoded.value, &again.writer, .{}, det, wire_read);
    try std.testing.expectEqualSlices(u8, input, again.written());

    // One level more is refused by the read, as it is for any type.
    const deeper = try nest(arena_state.allocator(), 9, .{ .text = "x" });
    const deeper_input = try deterministicBytes(Json, deeper);
    defer allocator.free(deeper_input);
    @memcpy(region.bytes[0..deeper_input.len], deeper_input);
    try std.testing.expectError(error.CborNestingTooDeep, wire.decodeInto(zerde.cbor, Json, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..deeper_input.len], .{}, wire_read));
}

test "the bounds of an untagged union count each level of nesting once, in a decode and in the rebuild of an encode" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value = try ladder(arena_state.allocator(), 8);
    const input = try deterministicBytes(Ladder, value);
    defer allocator.free(input);

    const sizes = comptime wire.regionSizes(zerde.cbor, Ladder, .{}, ladder_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, Ladder, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, ladder_read);
    try std.testing.expect(decoded.used <= sizes.output);

    var encode_arena: [wire.encodeArenaSize(zerde.cbor, Ladder, .{}, ladder_read)]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&encode_arena);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Ladder, &fixed, region.memory(), decoded.value, &again.writer, .{}, det, ladder_read);
    try std.testing.expectEqualSlices(u8, input, again.written());

    // A resumable decode of it, in a region of exactly its bound.
    const resumable_sizes = comptime wire.resumableRegionSizes(Ladder, .{}, ladder_read);
    var decoder: wire.Resumable(Ladder, .{}, ladder_read) = undefined;
    decoder.init(region.bytes[2048..][0..resumable_sizes.output], region.base());
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expect((try decoder.finish()).used <= resumable_sizes.output);
}

test "the rebuild for a check below union nesting is in regionSizes" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Four arrays, then a struct, its list and the structs in it: seven containers, below the eight the config allows.
    const cells: [8]Cell = @splat(.{ .a = @splat(1) });
    const chain4: Chain4 = .{ .leaf = .{ .cells = &cells } };
    const chain3: Chain3 = .{ .next = try arena.dupe(Chain4, &.{chain4}) };
    const chain2: Chain2 = .{ .next = try arena.dupe(Chain3, &.{chain3}) };
    const chain1: Chain1 = .{ .next = try arena.dupe(Chain2, &.{chain2}) };
    const current: Checked = .{ .next = try arena.dupe(Chain1, &.{chain1}) };
    const input = try deterministicBytes(Checked, current);
    defer allocator.free(input);
    const sizes = comptime wire.regionSizes(zerde.cbor, Checked, .{}, checked_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, Checked, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, checked_read);
    try std.testing.expect(decoded.used <= sizes.output);
    // The check rebuilds the struct and its list outside what the read keeps, in the same region: without room for it the read fails.
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(zerde.cbor, Checked, region.bytes[1024..][0..decoded.used], &scratch, region.base(), region.bytes[0..input.len], .{}, checked_read));
    // The same read, resumably, into a region of exactly its bound.
    const resumable_sizes = comptime wire.resumableRegionSizes(Checked, .{}, checked_read);
    var decoder: wire.Resumable(Checked, .{}, checked_read) = undefined;
    decoder.init(region.bytes[2048..][0..resumable_sizes.output], region.base());
    for (input) |byte| _ = try decoder.feed(&.{byte});
    const resumed = try decoder.finish();
    try std.testing.expect(resumed.used <= resumable_sizes.output);
}

test "an untagged union round-trips through the wire layout" {
    const input = [_]u8{ 0x63, 'a', 'b', 'c' };
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const decoded = try wire.decode(zerde.cbor, UntaggedWire, &arena, region.base(), region.bytes[0..input.len], .{}, wire_read);
    try std.testing.expectEqual(@as(u8, 0), decoded.tag);
    try std.testing.expectEqualStrings("abc", try region.memory().bytesOf(decoded.payload.text));
    const number = try wire.decode(zerde.cbor, UntaggedWire, &arena, region.base(), &.{0x07}, .{}, wire_read);
    try std.testing.expectEqual(@as(u8, 1), number.tag);
    try std.testing.expectEqual(@as(i64, 7), number.payload.number);
}

// ---- 14. a differential test against zerde.Value ---------------------------------------------------------------------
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
/// integer field takes a float of the tree whose value is whole and in range, as JSON does and CBOR does not.
fn accepts(comptime T: type, comptime json: bool, tree: Tree) bool {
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
            if (tree != .array) return false;
            for (tree.array) |item| if (!accepts(p.child, json, item)) return false;
            return true;
        },
        .@"struct" => {
            if (tree != .object) return false;
            for (tree.object) |member| if (!accepts(T.Value, json, member.value)) return false;
            return true;
        },
        .@"union" => |u| {
            const index = variantOf(T, tree) orelse return false;
            inline for (u.field_types, 0..) |Variant, i| if (i == index) return accepts(Variant, json, tree);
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
    if (accepts(T, Format == zerde.json, tree)) {
        const read = try result;
        defer zerde.free(allocator, read);
        if (!writes_back) return;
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
