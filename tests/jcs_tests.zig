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
