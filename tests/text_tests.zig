//! Numbers and strings of the text formats: exact integers, floats that read back, and escapes.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const expectWindows = support.expectWindows;
const expectJsonText = support.expectJsonText;
const expectJsonError = support.expectJsonError;
const wire = support.wire;
const Region = support.Region;
const decodeWithin = support.decodeWithin;
const decodeWithinAs = support.decodeWithinAs;
const longName = support.longName;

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
    try expectIntegral(u256, 100000000000000000000000000000000000000000000000000, "1e50");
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
    const w = try support.decodeArena(zerde.json, Fields, &arena, region.base(), region.bytes[0..input.len], .{}, .{ .limits = .{ .max_items = 16, .max_string_len = 16 } });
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
    // The mantissa has 12 bits, the most that the check of an 8-bit field lets through.
    try expectZonFieldError(u8, error.IntegerOverflow, "0x888p-3");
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

test "every text format reads a number once, in the type of its field, with `_` in it or without" {
    const Case = struct { text: []const u8, half: f16, single: f32, double: f64 };
    for ([_]Case{
        // Zeros and `_` inside a number are not at its end.
        .{ .text = "0.0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0000000000000000000012345678901234569755", .half = 0, .single = 1.2345678901234569755e-41, .double = 1.2345678901234569755e-41 },
        // Just above the middle of two values of the field, where a double is the middle itself.
        .{ .text = "1.00000005960464477539062500001", .half = 1, .single = 0x1.000002p0, .double = 0x1.000001p0 },
        .{ .text = "10.37890625000000000001", .half = 0x1.4c4p3, .single = 10.37890625, .double = 10.37890625 },
        .{ .text = "9_007_199_254_740_993.00000000001", .half = std.math.inf(f16), .single = 0x1p53, .double = 0x1.0000000000001p53 },
    }) |case| {
        inline for (.{ zerde.toml, zerde.yaml, zerde.zon, zerde.json }, .{ "x = ", "x: ", ".{ .x = ", "{\"x\":" }, .{ "", "", " }", "}" }) |Format, head, tail| {
            // JSON has no `_`.
            if (Format != zerde.json or std.mem.indexOfScalar(u8, case.text, '_') == null) {
                const input = try std.mem.concat(allocator, u8, &.{ head, case.text, tail });
                defer allocator.free(input);
                try std.testing.expectEqual(case.double, (try zerde.parseSlice(Format, struct { x: f64 }, allocator, input)).x);
                try std.testing.expectEqual(case.single, (try zerde.parseSlice(Format, struct { x: f32 }, allocator, input)).x);
                const half = zerde.parseSlice(Format, struct { x: f16 }, allocator, input);
                if (std.math.isInf(case.half)) try std.testing.expectError(error.FloatOutOfRange, half) else try std.testing.expectEqual(case.half, (try half).x);
            }
        }
        // The YAML writer asks whether a string is a number.
        try support.expectWritesBack(zerde.yaml, struct { x: []const u8 }, .{ .x = case.text }, .{});
    }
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

test "YAML reads a number prefix in lower case, and a sign only before 0x and 0b" {
    // PyYAML writes these strings plain.
    for ([_][]const u8{ "0X1A", "0O7", "0B11", "-0X1A", "+0B11", "+0o7", "-0o7" }) |word| {
        var source: [32]u8 = undefined;
        const text = try zerde.parseSlice(zerde.yaml, struct { x: []const u8 }, allocator, try std.fmt.bufPrint(&source, "x: {s}\n", .{word}));
        defer allocator.free(text.x);
        try std.testing.expectEqualStrings(word, text.x);
    }
    const numbers = try zerde.parseSlice(zerde.yaml, struct { a: i32, b: i32, c: i32, d: i32, e: i32 }, allocator, "a: 0o17\nb: 0b11\nc: +0x1A\nd: -0b11\ne: 0x1a\n");
    try std.testing.expectEqualDeep(@TypeOf(numbers){ .a = 15, .b = 3, .c = 26, .d = -3, .e = 26 }, numbers);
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

// ---- a rewritten string is measured first and written once, at its exact length ---------------------------

/// The bytes of an arena that `input` decodes into, when it is given `size` bytes and no more.
fn decodeInExactly(comptime Format: type, comptime T: type, size: usize, input: []const u8, comptime serde_cfg: anytype) !usize {
    const region = try allocator.alignedAlloc(u8, .@"16", input.len + size);
    defer allocator.free(region);
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    _ = try support.decodeArena(Format, T, &arena, @intFromPtr(region.ptr), region[0..input.len], serde_cfg, .{});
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
    try std.testing.expectEqual(@as(usize, 100 + 256), wire.sizes(.{ .whole = zerde.json }, TextBox, .{}, .{}).total());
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
    const std_cfg = .{ .bytes = zerde.BytesEncoding.base64 };
    const url_cfg = .{ .bytes = zerde.BytesEncoding.base64url };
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
    const from_escaped = try support.decodeArena(zerde.json, BigBytes, &arena_escaped, region.base(), region.bytes[0..escaped.items.len], std_cfg, .{});
    var arena_plain = std.heap.FixedBufferAllocator.init(region.bytes[24576..][0..2682]);
    const from_plain = try support.decodeArena(zerde.json, BigBytes, &arena_plain, region.base(), region.bytes[8192..][0..plain.items.len], std_cfg, .{});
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
    try std.testing.expectEqual(@as(usize, 1000 + 256), wire.sizes(.{ .whole = zerde.json }, BytesBox, std_cfg, .{}).total());
}

test "a long string that is rewritten fits an arena of exactly the bound, while its buffer grows and after" {
    const Long = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 2700 } } };
    };
    const cfg = .{ .limits = .{ .max_string_len = 4096 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Long, .{}, cfg);
    // A rewritten string is written once, at its length, so it costs nothing more while it is built.
    try std.testing.expectEqual(@as(usize, 2700 + 256), bound.total());
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(allocator);
    try plain.appendSlice(allocator, "{\"s\":\"");
    for (0..2699) |_| try plain.append(allocator, 'a');
    try plain.appendSlice(allocator, "\\n\"}");
    _ = try decodeWithin(zerde.json, Long, bound, plain.items, cfg);
    _ = try decodeWithin(zerde.json, Long, bound, plain.items, .{ .limits = .{ .max_string_len = 4096, .max_input_bytes = 8192 } });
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
    const small_cfg = .{ .limits = .{ .max_string_len = 1000 } };
    _ = try decodeWithin(zerde.json, Optional, comptime wire.sizes(.{ .whole = zerde.json }, Optional, .{}, small_cfg), optional_input.items, small_cfg);
    var variant_input: std.ArrayList(u8) = .empty;
    defer variant_input.deinit(allocator);
    try variant_input.appendSlice(allocator, "{\"v\":{\"a\":\"");
    try variant_input.appendSlice(allocator, small.items);
    try variant_input.appendSlice(allocator, "\\n\"}}");
    _ = try decodeWithin(zerde.json, Holder2, comptime wire.sizes(.{ .whole = zerde.json }, Holder2, .{}, small_cfg), variant_input.items, small_cfg);
    // Base64 whose token is built and then decoded: 2700 bytes of bytes are a token of 3600.
    const Bytes = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 2700 } } };
    };
    const bytes_cfg = .{ .limits = .{ .max_string_len = 8192 } };
    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(allocator);
    try token.appendSlice(allocator, "{\"b\":\"");
    for (0..3596) |_| try token.append(allocator, 'A');
    try token.appendSlice(allocator, "\\/AAA\"}");
    _ = try decodeWithinAs(zerde.json, Bytes, comptime wire.sizes(.{ .whole = zerde.json }, Bytes, .{}, bytes_cfg), token.items, .{ .bytes = .base64 }, bytes_cfg);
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
