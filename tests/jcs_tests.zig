//! RFC 8785 (JSON Canonicalization Scheme): the number text, the check that a text is canonical, and the examples of the RFC.

const std = @import("std");
const zerde = @import("zerde");
const json = zerde.json;

const numbers = @embedFile("jcs/numbers.txt");

fn canonicalText(buffer: *[json.float_text_max]u8, value: f64) []const u8 {
    return json.canonicalNumberText(buffer, value);
}

test "the text of every vector is what ECMAScript writes, and is canonical" {
    var lines = std.mem.tokenizeScalar(u8, numbers, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ').?;
        const bits = try std.fmt.parseInt(u64, line[0..space], 16);
        const expected = line[space + 1 ..];
        var buffer: [json.float_text_max]u8 = undefined;
        try std.testing.expectEqualStrings(expected, canonicalText(&buffer, @bitCast(bits)));
        try json.verifyCanonical(expected);
        // The same text read as a float is the number it came from, except that a zero loses its sign.
        const back = try std.fmt.parseFloat(f64, expected);
        const original: f64 = @bitCast(bits);
        if (original == 0) try std.testing.expectEqual(@as(f64, 0), back) else try std.testing.expectEqual(original, back);
        count += 1;
    }
    try std.testing.expect(count > 10000);
}

test "RFC 8785 appendix B" {
    const cases = [_]struct { u64, []const u8 }{
        .{ 0x0000000000000000, "0" },
        .{ 0x8000000000000000, "0" },
        .{ 0x0000000000000001, "5e-324" },
        .{ 0x8000000000000001, "-5e-324" },
        .{ 0x7fefffffffffffff, "1.7976931348623157e+308" },
        .{ 0xffefffffffffffff, "-1.7976931348623157e+308" },
        .{ 0x4340000000000000, "9007199254740992" },
        .{ 0xc340000000000000, "-9007199254740992" },
        .{ 0x4430000000000000, "295147905179352830000" },
        .{ 0x44b52d02c7e14af5, "9.999999999999997e+22" },
        .{ 0x44b52d02c7e14af6, "1e+23" },
        .{ 0x44b52d02c7e14af7, "1.0000000000000001e+23" },
        .{ 0x444b1ae4d6e2ef4e, "999999999999999700000" },
        .{ 0x444b1ae4d6e2ef4f, "999999999999999900000" },
        .{ 0x444b1ae4d6e2ef50, "1e+21" },
        .{ 0x3eb0c6f7a0b5ed8c, "9.999999999999997e-7" },
        .{ 0x3eb0c6f7a0b5ed8d, "0.000001" },
    };
    for (cases) |case| {
        var buffer: [json.float_text_max]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], canonicalText(&buffer, @bitCast(case[0])));
        try json.verifyCanonical(case[1]);
    }
}

test "RFC 8785 section 3.2.2.3 number table" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 333333333.3333332, "333333333.3333332" },
        .{ 333333333.33333325, "333333333.33333325" },
        .{ 333333333.3333333, "333333333.3333333" },
        .{ 333333333.3333334, "333333333.3333334" },
        .{ 333333333.33333343, "333333333.33333343" },
        .{ -0.0000033333333333333333, "-0.0000033333333333333333" },
        .{ 1424953923781206.2, "1424953923781206.2" },
    };
    for (cases) |case| {
        var buffer: [json.float_text_max]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], canonicalText(&buffer, case[0]));
        try json.verifyCanonical(case[1]);
    }
}

test "verifyCanonical accepts canonical text" {
    const accepted = [_][]const u8{
        "null",
        "true",
        "false",
        "0",
        "-1",
        "123456789012345",
        "1e+21",
        "0.5",
        "\"\"",
        "\"a/b\"",
        "\"\\u000f\\n\\\"\\\\\"",
        "\"\x7f\"",
        "\"\u{20ac}\"",
        "[]",
        "{}",
        "[[],{}]",
        "[1,2,[3,[4]],{\"a\":[]}]",
        "{\"\\r\":1,\"1\":2,\"\u{80}\":3,\"\u{f6}\":4,\"\u{20ac}\":5,\"\u{1f600}\":6,\"\u{fb33}\":7}",
        "{\"a\":1,\"b\":{\"a\":2,\"b\":3}}",
        "{\"a\":1,\"aa\":2,\"b\":3}",
        "{\"\\u0000\":1,\"\\u0001\":2}",
    };
    for (accepted) |text| {
        json.verifyCanonical(text) catch |err| {
            std.debug.print("refused {s}: {s}\n", .{ text, @errorName(err) });
            return err;
        };
        try std.testing.expect(json.isCanonical(text));
    }
}

test "verifyCanonical refuses text that is not canonical" {
    const cases = [_]struct { []const u8, anyerror }{
        .{ " 1", error.NonCanonicalJson },
        .{ "1 ", error.NonCanonicalJson },
        .{ "\n1", error.NonCanonicalJson },
        .{ "[1, 2]", error.NonCanonicalJson },
        .{ "[1 ,2]", error.NonCanonicalJson },
        .{ "[ 1]", error.NonCanonicalJson },
        .{ "[1 ]", error.NonCanonicalJson },
        .{ "[ ]", error.NonCanonicalJson },
        .{ "{\"a\" :1}", error.NonCanonicalJson },
        .{ "{\"a\": 1}", error.NonCanonicalJson },
        .{ "{ \"a\":1}", error.NonCanonicalJson },
        .{ "{ }", error.NonCanonicalJson },
        .{ "\"\\/\"", error.NonCanonicalJson },
        .{ "\"\\u000A\"", error.NonCanonicalJson },
        .{ "\"\\u001F\"", error.NonCanonicalJson },
        .{ "\"\\u000a\"", error.NonCanonicalJson },
        .{ "\"\\u000d\"", error.NonCanonicalJson },
        .{ "\"\\u0009\"", error.NonCanonicalJson },
        .{ "\"\\u000c\"", error.NonCanonicalJson },
        .{ "\"\\u0020\"", error.NonCanonicalJson },
        .{ "\"\\u0008\"", error.NonCanonicalJson },
        .{ "\"\\u0041\"", error.NonCanonicalJson },
        .{ "\"\\u20ac\"", error.NonCanonicalJson },
        .{ "\"\\ud83d\\ude00\"", error.NonCanonicalJson },
        .{ "1.0", error.NonCanonicalJson },
        .{ "1E2", error.NonCanonicalJson },
        .{ "1e2", error.NonCanonicalJson },
        .{ "1e+2", error.NonCanonicalJson },
        .{ "-0", error.NonCanonicalJson },
        .{ "0.0", error.NonCanonicalJson },
        .{ "0.10", error.NonCanonicalJson },
        .{ "100000000000000000000000", error.NonCanonicalJson },
        .{ "9007199254740993", error.NonCanonicalJson },
        .{ "0.0000001", error.NonCanonicalJson },
        .{ "{\"b\":1,\"a\":2}", error.NonCanonicalJson },
        .{ "{\"aa\":1,\"a\":2}", error.NonCanonicalJson },
        .{ "{\"\u{fb33}\":1,\"\u{1f600}\":2}", error.NonCanonicalJson },
        .{ "{\"\\n\u{fb33}\":1,\"\\n\u{1f600}\":2}", error.NonCanonicalJson },
        .{ "{\"a\":1,\"a\":2}", error.DuplicateField },
        .{ "{\"a\":1,\"b\":2,\"b\":3}", error.DuplicateField },
        .{ "{\"\\n\":1,\"\\n\":2}", error.DuplicateField },
        .{ "1e400", error.InexactNumber },
        .{ "1_0", error.TrailingCharacters },
        .{ "0x10", error.TrailingCharacters },
        .{ "01", error.TrailingCharacters },
        .{ "inf", error.UnexpectedToken },
        .{ "-", error.UnexpectedEndOfInput },
        .{ "-x", error.InvalidNumber },
        .{ "1.", error.InvalidNumber },
        .{ "", error.UnexpectedEndOfInput },
        .{ "[", error.UnexpectedEndOfInput },
        .{ "[1", error.UnexpectedEndOfInput },
        .{ "{\"a\"", error.UnexpectedEndOfInput },
        .{ "{\"a\":", error.UnexpectedEndOfInput },
        .{ "[1,]", error.UnexpectedToken },
        .{ "{a:1}", error.UnexpectedToken },
        .{ "{\"a\"1}", error.UnexpectedToken },
        .{ "[1}", error.UnexpectedToken },
        .{ "1 2", error.NonCanonicalJson },
        .{ "12]", error.TrailingCharacters },
        .{ "tru", error.UnexpectedToken },
        .{ "\"\x01\"", error.InvalidStringCharacter },
        .{ "\"\xff\"", error.InvalidUtf8 },
        .{ "\"\\ud83d\"", error.InvalidUnicodeSurrogate },
        .{ "\"\\x\"", error.InvalidStringEscape },
        .{ "\"\\u12g4\"", error.InvalidUnicodeEscape },
        .{ "\"abc", error.UnexpectedEndOfInput },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], json.verifyCanonical(case[0]));
        try std.testing.expect(!json.isCanonical(case[0]));
    }
}

test "verifyCanonical keeps a stack of 128 levels" {
    var buffer: [300]u8 = undefined;
    @memset(buffer[0..128], '[');
    @memset(buffer[128..256], ']');
    try json.verifyCanonical(buffer[0..256]);
    @memset(buffer[0..129], '[');
    @memset(buffer[129..258], ']');
    try std.testing.expectError(error.JsonNestingTooDeep, json.verifyCanonical(buffer[0..258]));
}

test "an integer of fifteen digits is canonical and a long one is judged by its f64" {
    try json.verifyCanonical("999999999999999");
    try json.verifyCanonical("-999999999999999");
    try json.verifyCanonical("1000000000000000");
    try json.verifyCanonical("9007199254740992");
    try std.testing.expectError(error.NonCanonicalJson, json.verifyCanonical("9007199254740993"));
    try std.testing.expectError(error.NonCanonicalJson, json.verifyCanonical("1152921504606846976"));
    try json.verifyCanonical("295147905179352830000");
}

test "the keys of a canonical object are in UTF-16 order, which differs from UTF-8 order after U+E000" {
    try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, "\u{fb33}", "\u{1f600}"));
    try json.verifyCanonical("{\"\u{1f600}\":1,\"\u{fb33}\":2}");
    try std.testing.expectError(error.NonCanonicalJson, json.verifyCanonical("{\"\u{fb33}\":1,\"\u{1f600}\":2}"));
}

// ---- typed writes -------------------------------------------------------------------------------------------

const allocator = std.testing.allocator;

/// The typed canonical write that streams (`WriteConfig.canonical`), as an owned string.
fn streamed(value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try json.serializeWith(&out.writer, value, .{}, .{ .canonical = true });
    return out.toOwnedSlice();
}

/// The typed canonical write that has an allocator (`serializeCanonical`).
fn buffered(value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try json.serializeCanonical(allocator, &out.writer, value, .{}, .{});
    return out.toOwnedSlice();
}

fn expectStreamed(expected: []const u8, value: anytype) !void {
    const text = try streamed(value);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
    try json.verifyCanonical(text);
    const again = try buffered(value);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(expected, again);
}

test "a struct is written with its keys in UTF-16 order" {
    const Keys = struct {
        zeta: u8,
        alpha: u8,
        @"\u{fb33}": u8,
        @"\u{1f600}": u8,
        @"\u{20ac}": u8,
        @"\u{80}": u8,
        @"1": u8,
    };
    try expectStreamed(
        "{\"1\":7,\"alpha\":2,\"zeta\":1,\"\u{80}\":6,\"\u{20ac}\":5,\"\u{1f600}\":4,\"\u{fb33}\":3}",
        Keys{ .zeta = 1, .alpha = 2, .@"\u{fb33}" = 3, .@"\u{1f600}" = 4, .@"\u{20ac}" = 5, .@"\u{80}" = 6, .@"1" = 7 },
    );
}

test "a canonical write has no rename or order to choose but its own" {
    const Plain = struct { b: u8, a: u8 };
    try expectStreamed("{\"a\":2,\"b\":1}", Plain{ .b = 1, .a = 2 });
    // Without `canonical` the fields keep their declared order.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try json.serialize(&out.writer, Plain{ .b = 1, .a = 2 });
    try std.testing.expectEqualStrings("{\"b\":1,\"a\":2}", out.written());
}

/// Writes `value` canonically and reads it back as its own type.
fn expectRoundTrip(comptime T: type, value: T, expected: []const u8) !void {
    const text = try streamed(value);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
    try json.verifyCanonical(text);
    try std.testing.expectEqual(value, try json.parseSlice(T, allocator, text));
}

test "an integer is written only when f64 holds it exactly and its text names it" {
    // Up to 2^53 the integer's own digits.
    try expectRoundTrip(u64, 1 << 53, "9007199254740992");
    try expectRoundTrip(i64, -(1 << 53), "-9007199254740992");
    try expectRoundTrip(i128, 0, "0");
    try expectRoundTrip(u8, 255, "255");
    // Above it, the canonical text of the f64, which reads back as the same integer.
    try expectRoundTrip(u64, 1 << 54, "18014398509481984");
    try expectRoundTrip(i64, -(1 << 54), "-18014398509481984");
    try expectRoundTrip(i128, 1_000_000_000_000_000_000_000, "1e+21");
    try expectRoundTrip(i128, -1_000_000_000_000_000_000_000, "-1e+21");
    try expectRoundTrip(u128, 10_000_000_000_000_000_000_000, "1e+22");
    // Not held by f64, or named by another integer.
    try std.testing.expectError(error.InexactNumber, streamed(@as(u64, (1 << 53) + 1)));
    try std.testing.expectError(error.InexactNumber, streamed(@as(i64, -(1 << 53) - 1)));
    try std.testing.expectError(error.InexactNumber, streamed(@as(u64, 1 << 60)));
    try std.testing.expectError(error.InexactNumber, streamed(@as(u64, std.math.maxInt(u64))));
    try std.testing.expectError(error.InexactNumber, streamed(@as(u64, 1152921504606847000)));
    try std.testing.expectError(error.InexactNumber, streamed(@as(i128, 1_000_000_000_000_000_000_000_000_000_000)));
    try std.testing.expectError(error.InexactNumber, buffered(@as(u64, 1 << 60)));
    // A comptime integer goes by the same rule.
    const big = try streamed(1 << 54);
    defer allocator.free(big);
    try std.testing.expectEqualStrings("18014398509481984", big);
    try std.testing.expectError(error.InexactNumber, streamed(1 << 60));
    // A struct field and an array item are checked the same way.
    try std.testing.expectError(error.InexactNumber, streamed(struct { n: u64 }{ .n = (1 << 53) + 1 }));
    try std.testing.expectError(error.InexactNumber, streamed([_]u64{ 1, (1 << 53) + 1 }));
}

test "a float is written as ECMAScript writes it, and a zero loses its sign" {
    try expectStreamed("0.5", @as(f64, 0.5));
    try expectStreamed("0", @as(f64, -0.0));
    try expectStreamed("0", @as(f32, -0.0));
    try expectStreamed("1e+21", @as(f64, 1e21));
    try expectStreamed("1e-7", @as(f64, 1e-7));
    try expectStreamed("100", @as(f64, 100));
    try expectStreamed("0.10000000149011612", @as(f32, 0.1));
    try std.testing.expectError(error.NonFiniteFloat, streamed(std.math.nan(f64)));
    try std.testing.expectError(error.NonFiniteFloat, streamed(std.math.inf(f32)));
}

test "every class of f32 and f16 reads back unchanged" {
    var prng = std.Random.DefaultPrng.init(0x8785);
    const random = prng.random();
    var classes: std.ArrayList(f32) = .empty;
    defer classes.deinit(allocator);
    try classes.appendSlice(allocator, &.{ 0, 1.0e-45, 1.1754942e-38, std.math.floatMax(f32), -std.math.floatMax(f32), 0.1, 16777216, 3.4e38 });
    for (0..2000) |_| {
        const value: f32 = @bitCast(random.int(u32));
        if (std.math.isFinite(value)) try classes.append(allocator, value);
    }
    for (classes.items) |value| {
        const text = try streamed(value);
        defer allocator.free(text);
        try json.verifyCanonical(text);
        const back = try json.parseSlice(f32, allocator, text);
        try std.testing.expectEqual(value + 0.0, back + 0.0);
    }
    var bits: u32 = 0;
    while (bits < 1 << 16) : (bits += 1) {
        const value: f16 = @bitCast(@as(u16, @intCast(bits)));
        if (!std.math.isFinite(value)) continue;
        const text = try streamed(value);
        defer allocator.free(text);
        const back = try json.parseSlice(f16, allocator, text);
        try std.testing.expectEqual(value + 0.0, back + 0.0);
    }
}

test "an f80 or f128 is written only when f64 holds it and its text reads back as its own type" {
    inline for (.{ f80, f128 }) |T| {
        for ([_]T{ 0.5, -2.5, 1125899906842624 }) |value| {
            const text = try streamed(value);
            defer allocator.free(text);
            try std.testing.expectEqual(value, try json.parseSlice(T, allocator, text));
        }
        // These hold f64 0.1 and 2^60, whose texts `0.1` and `1152921504606847000` are other values in this type.
        try std.testing.expectError(error.InexactNumber, streamed(@as(T, @as(f64, 0.1))));
        try std.testing.expectError(error.InexactNumber, streamed(@as(T, 1152921504606846976)));
        try std.testing.expectError(error.InexactNumber, streamed(@as(T, 1) / 3));
    }
}

test "the untagged float of a union has no point, so a canonical 2 reads back as the integer variant" {
    const Number = union(enum) {
        whole: i64,
        real: f64,
        pub const serde = .{ .union_repr = .untagged };
    };
    try expectStreamed("2", Number{ .real = 2.0 });
    try expectStreamed("2.5", Number{ .real = 2.5 });
    const back = try json.parseSlice(Number, allocator, "2");
    try std.testing.expectEqual(@as(i64, 2), back.whole);
    // Plain JSON keeps the float apart.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try json.serialize(&out.writer, Number{ .real = 2.0 });
    try std.testing.expectEqualStrings("2.0", out.written());
}

// ---- Raw, extras, maps and hooks ----------------------------------------------------------------------------

const WithExtras = struct {
    b: u8,
    d: u8,
    rest: json.Raw,
    pub const serde = .{ .extras = "rest" };
};

fn extrasWrite(comptime write: anytype, rest: []const u8) ![]u8 {
    return write(WithExtras{ .b = 1, .d = 2, .rest = .{ .bytes = rest } });
}

test "the extras members are merged among the declared ones in UTF-16 order" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{}", "{\"b\":1,\"d\":2}" },
        .{ "{\"a\":0}", "{\"a\":0,\"b\":1,\"d\":2}" },
        .{ "{\"c\":0}", "{\"b\":1,\"c\":0,\"d\":2}" },
        .{ "{\"e\":0}", "{\"b\":1,\"d\":2,\"e\":0}" },
        .{ "{\"a\":0,\"c\":3,\"e\":0,\"f\":[1,{\"x\":2}]}", "{\"a\":0,\"b\":1,\"c\":3,\"d\":2,\"e\":0,\"f\":[1,{\"x\":2}]}" },
        .{ "{\"\u{1f600}\":0}", "{\"b\":1,\"d\":2,\"\u{1f600}\":0}" },
    };
    for (cases) |case| {
        inline for (.{ streamed, buffered }) |write| {
            const text = try extrasWrite(write, case[0]);
            defer allocator.free(text);
            try std.testing.expectEqualStrings(case[1], text);
            try json.verifyCanonical(text);
        }
    }
    // A member that repeats a declared one, before it, between or after, is refused in both modes.
    for ([_][]const u8{ "{\"b\":0}", "{\"a\":0,\"d\":0}", "{\"a\":1,\"b\":0,\"c\":3}" }) |rest| {
        try std.testing.expectError(error.DuplicateField, extrasWrite(streamed, rest));
        try std.testing.expectError(error.DuplicateField, extrasWrite(buffered, rest));
    }
}

test "extras that are not canonical are refused by the stream and canonicalized by serializeCanonical" {
    const rest = "{ \"e\" : 1.0 , \"c\" : [ 2 ,3 ] }";
    try std.testing.expectError(error.NonCanonicalJson, extrasWrite(streamed, rest));
    const text = try extrasWrite(buffered, rest);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"b\":1,\"c\":[2,3],\"d\":2,\"e\":1}", text);
    // A number the canonical form cannot carry is refused there too.
    try std.testing.expectError(error.InexactNumber, extrasWrite(buffered, "{\"x\":9007199254740993}"));
}

test "a Raw item is canonical, canonicalized or refused" {
    const Holder = struct { raw: json.Raw };
    const canonical_text = "{\"a\":[1,2.5],\"b\":null}";
    const Holding = struct {
        fn write(comptime how: anytype, text: []const u8) ![]u8 {
            return how(Holder{ .raw = .{ .bytes = text } });
        }
    };
    const kept = try Holding.write(streamed, canonical_text);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("{\"raw\":{\"a\":[1,2.5],\"b\":null}}", kept);
    try std.testing.expectError(error.NonCanonicalJson, Holding.write(streamed, "{\"b\":null,\"a\":1}"));
    try std.testing.expectError(error.NonCanonicalJson, Holding.write(streamed, " 1"));
    const fixed = try Holding.write(buffered, "{ \"b\" : null, \"a\" : [1.0, 2.50] }");
    defer allocator.free(fixed);
    try std.testing.expectEqualStrings("{\"raw\":{\"a\":[1,2.5],\"b\":null}}", fixed);
    try std.testing.expectError(error.InexactNumber, Holding.write(buffered, "9007199254740993"));
    try std.testing.expectError(error.DuplicateField, Holding.write(buffered, "{\"a\":1,\"a\":2}"));
}

test "a SortedMap is sorted by serializeCanonical and refused by the stream at compile time" {
    const Map = zerde.SortedMap(u8);
    // Stored in length-first order: `bb`, then U+FB33 (three bytes), then U+1F600 (four).
    const map: Map = .{ .entries = &.{
        .{ .key = "bb", .value = 1 },
        .{ .key = "\u{fb33}", .value = 2 },
        .{ .key = "\u{1f600}", .value = 3 },
    } };
    const text = try buffered(map);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"bb\":1,\"\u{1f600}\":3,\"\u{fb33}\":2}", text);
    try json.verifyCanonical(text);
    const empty = try buffered(Map{ .entries = &.{} });
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("{}", empty);
    // Nested in a struct and an array.
    const nested = try buffered([_]struct { m: Map }{.{ .m = map }});
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("[{\"m\":{\"bb\":1,\"\u{1f600}\":3,\"\u{fb33}\":2}}]", nested);
    // A hand-built map with a repeated key is refused.
    const twice: Map = .{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } } };
    try std.testing.expectError(error.DuplicateField, buffered(twice));
}

const Hook = struct {
    keys: []const []const u8,

    pub fn zerdeEncode(self: Hook, encoder: anytype) anyerror!void {
        try encoder.beginMap(self.keys.len);
        for (self.keys, 0..) |key, index| {
            try encoder.writeText(key);
            try encoder.writeInt(@intCast(index));
        }
        try encoder.endMap();
    }
};

const IntegerHook = struct {
    n: i128,
    pub fn zerdeEncode(self: IntegerHook, encoder: anytype) anyerror!void {
        try encoder.writeInt(self.n);
    }
};

test "an encode hook of a canonical write checks its keys, or has them sorted by serializeCanonical" {
    // A hook that writes one integer needs no allocator, and obeys the integer rule.
    const one = try streamed(IntegerHook{ .n = 1_000_000_000_000_000_000_000 });
    defer allocator.free(one);
    try std.testing.expectEqualStrings("1e+21", one);
    try std.testing.expectError(error.InexactNumber, streamed(IntegerHook{ .n = (1 << 53) + 1 }));
    try std.testing.expectError(error.InexactNumber, buffered(IntegerHook{ .n = (1 << 53) + 1 }));

    try expectStreamed("{\"a\":0,\"b\":1,\"\u{1f600}\":2,\"\u{fb33}\":3}", Hook{ .keys = &.{ "a", "b", "\u{1f600}", "\u{fb33}" } });
    // Out of order, and a repeat.
    try std.testing.expectError(error.NonCanonicalJson, streamed(Hook{ .keys = &.{ "b", "a" } }));
    try std.testing.expectError(error.NonCanonicalJson, streamed(Hook{ .keys = &.{ "\u{fb33}", "\u{1f600}" } }));
    try std.testing.expectError(error.NonCanonicalJson, streamed(Hook{ .keys = &.{ "aa", "a" } }));
    try std.testing.expectError(error.DuplicateField, streamed(Hook{ .keys = &.{ "a", "b", "b" } }));
    // serializeCanonical sorts them, and still refuses a repeat.
    const sorted = try buffered(Hook{ .keys = &.{ "\u{fb33}", "b", "\u{1f600}", "a" } });
    defer allocator.free(sorted);
    try std.testing.expectEqualStrings("{\"a\":3,\"b\":1,\"\u{1f600}\":2,\"\u{fb33}\":0}", sorted);
    try std.testing.expectError(error.DuplicateField, buffered(Hook{ .keys = &.{ "b", "a", "b" } }));
    // Keys of two maps in one value do not disturb each other.
    try expectStreamed("[{\"a\":0,\"c\":1},{\"a\":0,\"b\":1}]", [_]Hook{ .{ .keys = &.{ "a", "c" } }, .{ .keys = &.{ "a", "b" } } });
}

test "the encoder keeps the key before the one it writes, at most 1024 bytes" {
    var long: [1024]u8 = undefined;
    @memset(&long, 'k');
    var longer: [1025]u8 = undefined;
    @memset(&longer, 'k');
    const text = try streamed(Hook{ .keys = &.{&long} });
    defer allocator.free(text);
    try std.testing.expectEqual(@as(usize, 1024 + 6), text.len);
    try std.testing.expectError(error.KeyTooLong, streamed(Hook{ .keys = &.{&longer} }));
    // The key before it counts too: two keys of 600 bytes do not fit together.
    var first: [600]u8 = undefined;
    @memset(&first, 'a');
    var second: [600]u8 = undefined;
    @memset(&second, 'b');
    try std.testing.expectError(error.KeyTooLong, streamed(Hook{ .keys = &.{ &first, &second } }));
    const buffered_text = try buffered(Hook{ .keys = &.{ &second, &first } });
    defer allocator.free(buffered_text);
    try std.testing.expect(std.mem.startsWith(u8, buffered_text, "{\"aaa"));
}

test "an encoder that writes a raw item takes only canonical text" {
    const RawHook = struct {
        text: []const u8,
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.writeRaw(self.text);
        }
    };
    const kept = try streamed(RawHook{ .text = "{\"a\":1}" });
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("{\"a\":1}", kept);
    try std.testing.expectError(error.NonCanonicalJson, streamed(RawHook{ .text = "{\"a\": 1}" }));
    const fixed = try buffered(RawHook{ .text = "{\"b\":1.0,\"a\": 1}" });
    defer allocator.free(fixed);
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":1}", fixed);
}

// ---- the value writer and Value -----------------------------------------------------------------------------

test "a canonical value writer sorts by UTF-16 order, ignores key_order and keeps numbers exact" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = json.valueWriter(allocator, &out.writer, .{ .canonical = true, .key_order = .cbor });
    defer writer.deinit();
    try writer.beginMap();
    try writer.writeText("\u{fb33}");
    try writer.writeInt(1 << 54);
    try writer.writeText("\u{1f600}");
    try writer.writeFloat(-0.0);
    try writer.writeText("aa");
    try writer.writeRaw("[1.0, {\"b\":2, \"a\":1}]");
    try writer.writeText("a");
    try writer.writeInt(1_000_000_000_000_000_000_000);
    try writer.endMap();
    try writer.finish();
    try std.testing.expectEqualStrings("{\"a\":1e+21,\"aa\":[1,{\"a\":1,\"b\":2}],\"\u{1f600}\":0,\"\u{fb33}\":18014398509481984}", out.written());

    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    var inexact = json.valueWriter(allocator, &again.writer, .{ .canonical = true });
    defer inexact.deinit();
    try std.testing.expectError(error.InexactNumber, inexact.writeInt((1 << 53) + 1));
    try std.testing.expectError(error.NonFiniteFloat, inexact.writeFloat(std.math.inf(f64)));
    try std.testing.expectError(error.InexactNumber, inexact.writeRaw("9007199254740993"));
}

test "a Value is written canonically" {
    const input = "{\"numbers\":[333333333.3333333,1e30,4.50,2e-3],\"string\":\"\\u20ac$\\u000F\\u000aA'\\u0042\\u0022\\u005c\\\\\\\"\\/\",\"literals\":[null,true,false]}";
    var value = try zerde.value.parseSlice(json, allocator, input);
    defer value.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // 1e30 is held by an f64 reader as a float token, so it reads as a float here.
    try zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .canonical = true, .bytes = .list });
    try std.testing.expectEqualStrings("{\"literals\":[null,true,false],\"numbers\":[333333333.3333333,1e+30,4.5,0.002],\"string\":\"\u{20ac}$\\u000f\\nA'B\\\"\\\\\\\\\\\"/\"}", out.written());

    var big = try zerde.value.parseSlice(json, allocator, "[9007199254740993]");
    defer big.deinit(allocator);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.InexactNumber, zerde.value.serializeWith(allocator, zerde.json, &sink.writer, big, .{ .canonical = true, .bytes = .list }));
}

// ---- canonicalize -------------------------------------------------------------------------------------------

fn expectCanonicalize(expected: []const u8, input: []const u8) !void {
    const text = try json.canonicalize(allocator, input);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
    try json.verifyCanonical(text);
}

test "RFC 8785 section 3.2.3 sample, with the number that an f64 would round written as an f64 text" {
    const sample =
        \\{
        \\  "numbers": [333333333.3333333, 1E30, 4.50, 2e-3, 0.000000000000000000000000001],
        \\  "string": "\u20ac$\u000F\u000aA'\u0042\u0022\u005c\\\"\/",
        \\  "literals": [null, true, false]
        \\}
    ;
    try expectCanonicalize(
        "{\"literals\":[null,true,false],\"numbers\":[333333333.3333333,1e+30,4.5,0.002,1e-27],\"string\":\"\u{20ac}$\\u000f\\nA'B\\\"\\\\\\\\\\\"/\"}",
        sample,
    );
    // As the RFC gives it, the first number is not held by its f64 text.
    try std.testing.expectError(error.InexactNumber, json.canonicalize(allocator, "[333333333.33333329]"));
}

test "RFC 8785 section 3.2.3 key order" {
    const sample =
        \\{"\u20ac": "Euro Sign", "\r": "Carriage Return", "\ufb33": "Hebrew Letter Dalet With Dagesh",
        \\ "1": "One", "\ud83d\ude00": "Emoji: Grinning Face", "\u0080": "Control", "\u00f6": "Latin Small Letter O With Diaeresis"}
    ;
    try expectCanonicalize(
        "{\"\\r\":\"Carriage Return\",\"1\":\"One\",\"\u{80}\":\"Control\",\"\u{f6}\":\"Latin Small Letter O With Diaeresis\",\"\u{20ac}\":\"Euro Sign\"," ++
            "\"\u{1f600}\":\"Emoji: Grinning Face\",\"\u{fb33}\":\"Hebrew Letter Dalet With Dagesh\"}",
        sample,
    );
}

test "canonicalize keeps a number exactly or refuses it" {
    const same = [_]struct { []const u8, []const u8 }{
        .{ "1.0", "1" },
        .{ "1e2", "100" },
        .{ "1E+2", "100" },
        .{ "-0", "0" },
        .{ "-0.0", "0" },
        .{ "0.1", "0.1" },
        .{ "0.10", "0.1" },
        .{ "4.50", "4.5" },
        .{ "12300e-2", "123" },
        .{ "295147905179352830000", "295147905179352830000" },
        .{ "9007199254740992", "9007199254740992" },
        .{ "1000000000000000000000000000000", "1e+30" },
        .{ "10000000000000000000000000000000000000000000000000", "1e+49" },
        .{ "0.000000000000000000000000001", "1e-27" },
        .{ "5e-324", "5e-324" },
        .{ "1.7976931348623157e308", "1.7976931348623157e+308" },
    };
    for (same) |case| try expectCanonicalize(case[1], case[0]);
    const inexact = [_][]const u8{
        "9007199254740993",
        "-9007199254740993",
        "1152921504606846976",
        "333333333.33333329",
        "1e400",
        "-1e400",
        "1e-400",
        "0.1000000000000000055511151231257827",
        "12345678901234567890123456789012345678901234567890",
        "1.0000000000000001",
    };
    for (inexact) |input| try std.testing.expectError(error.InexactNumber, json.canonicalize(allocator, input));
}

test "canonicalize refuses what the reader refuses" {
    try std.testing.expectError(error.DuplicateField, json.canonicalize(allocator, "{\"a\":1,\"a\":2}"));
    try std.testing.expectError(error.DuplicateField, json.canonicalize(allocator, "{\"a\":1,\"\\u0061\":2}"));
    try std.testing.expectError(error.DuplicateField, json.canonicalize(allocator, "{\"x\":{\"b\":1,\"b\":2}}"));
    try std.testing.expectError(error.InvalidUnicodeSurrogate, json.canonicalize(allocator, "\"\\ud800\""));
    try std.testing.expectError(error.InvalidUtf8, json.canonicalize(allocator, "\"\xff\""));
    try std.testing.expectError(error.InvalidStringCharacter, json.canonicalize(allocator, "\"\x01\""));
    try std.testing.expectError(error.TrailingCharacters, json.canonicalize(allocator, "1 2"));
    try std.testing.expectError(error.UnexpectedEndOfInput, json.canonicalize(allocator, "[1,"));
    try std.testing.expectError(error.UnexpectedEndOfInput, json.canonicalize(allocator, ""));
    try std.testing.expectError(error.UnexpectedToken, json.canonicalize(allocator, "[01]"));
    try std.testing.expectError(error.UnexpectedToken, json.canonicalize(allocator, "[1,]"));
}

test "canonicalizeWith applies the read limits" {
    try std.testing.expectError(error.JsonNestingTooDeep, json.canonicalizeWith(allocator, "[[[1]]]", .{ .limits = .{ .max_depth = 2 } }));
    try expectCanonicalizeWith("[[[1]]]", "[ [ [ 1 ] ] ]", .{ .limits = .{ .max_depth = 3 } });
    try std.testing.expectError(error.TooManyItems, json.canonicalizeWith(allocator, "[1,2,3]", .{ .limits = .{ .max_items = 3 } }));
    try std.testing.expectError(error.StringTooLong, json.canonicalizeWith(allocator, "\"abcd\"", .{ .limits = .{ .max_string_len = 3 } }));
    try std.testing.expectError(error.StreamTooLong, json.canonicalizeWith(allocator, "[1,2,3]", .{ .limits = .{ .max_input_bytes = 6 } }));
    try expectCanonicalizeWith("[1,2,3]", "[1, 2, 3]", .{ .limits = .{ .max_input_bytes = 9 } });
    var deep: [300]u8 = undefined;
    @memset(deep[0..129], '[');
    @memset(deep[129..258], ']');
    try std.testing.expectError(error.JsonNestingTooDeep, json.canonicalize(allocator, deep[0..258]));
}

fn expectCanonicalizeWith(expected: []const u8, input: []const u8, comptime cfg: anytype) !void {
    const text = try json.canonicalizeWith(allocator, input, cfg);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "canonicalize of a canonical text is the same bytes" {
    const texts = [_][]const u8{
        "{\"a\":[1,2.5,{\"b\":null}],\"c\":\"\\u001f\\n\"}",
        "[0,-1,1e+21,1e-7,123456789012345680,9007199254740992]",
        "\"\u{1f600}\"",
    };
    for (texts) |text| {
        try json.verifyCanonical(text);
        try expectCanonicalize(text, text);
    }
}

test "a resumable canonical write streams in windows, with its Raw item checked" {
    const Frame = struct { raw: json.Raw, n: u128, a: u8 };
    const Writer = zerde.resumable.Writer(json, Frame, .{}, .{ .canonical = true });
    var window: [256]u8 = undefined;
    var good = Writer.init();
    const done = try good.fill(.{ .raw = .{ .bytes = "{\"x\":[1,2]}" }, .n = 1_000_000_000_000_000_000_000, .a = 7 }, &window);
    try std.testing.expect(done.done);
    try std.testing.expectEqualStrings("{\"a\":7,\"n\":1e+21,\"raw\":{\"x\":[1,2]}}", window[0..done.len]);
    var spaced = Writer.init();
    try std.testing.expectError(error.NonCanonicalJson, spaced.fill(.{ .raw = .{ .bytes = "{\"x\": 1}" }, .n = 1, .a = 7 }, &window));
    var inexact = Writer.init();
    try std.testing.expectError(error.InexactNumber, inexact.fill(.{ .raw = .{ .bytes = "1" }, .n = (1 << 53) + 1, .a = 7 }, &window));
}

test "an integer type wider than 128 bits goes by the same rule" {
    try expectRoundTrip(u256, 5, "5");
    try expectRoundTrip(u256, 1 << 54, "18014398509481984");
    try expectRoundTrip(i256, -(1 << 54), "-18014398509481984");
    try std.testing.expectError(error.InexactNumber, streamed(@as(u256, 1 << 60)));
    try std.testing.expectError(error.InexactNumber, streamed(@as(u256, 1) << 200));
    try std.testing.expectError(error.InexactNumber, streamed(-(@as(i256, 1) << 200)));
}

test "a Raw item and an extras object above 16 MiB are canonicalized by serializeCanonical" {
    // Just above `max_input_bytes`, the default limit of a read.
    const size = 16 * 1024 * 1024 + 2;
    // An object whose one value is the string of `size` bytes, so one buffer holds both inputs.
    const extras_text = try allocator.alloc(u8, size + 6);
    defer allocator.free(extras_text);
    @memcpy(extras_text[0..5], "{\"x\":");
    const text = extras_text[5..][0..size];
    @memset(text, 'a');
    text[0] = '"';
    text[size - 1] = '"';
    extras_text[5 + size] = '}';
    {
        const Holder = struct { raw: json.Raw };
        const written = try buffered(Holder{ .raw = .{ .bytes = text } });
        defer allocator.free(written);
        try std.testing.expectEqual(@as(usize, size + 8), written.len);
    }
    // The extras object goes through the same path.
    const with_extras = try buffered(WithExtras{ .b = 1, .d = 2, .rest = .{ .bytes = extras_text } });
    defer allocator.free(with_extras);
    try std.testing.expectEqual(@as(usize, size + 18), with_extras.len);
}

const FloatHook = struct {
    pub fn zerdeEncode(_: FloatHook, encoder: anytype) anyerror!void {
        try encoder.beginArray(3);
        try encoder.writeFloat(-0.0);
        try encoder.writeFloat(1e21);
        try encoder.writeFloat(0.5);
        try encoder.endArray();
    }
};

test "an encode hook writes floats by the canonical rule" {
    try expectStreamed("[0,1e+21,0.5]", FloatHook{});
}
