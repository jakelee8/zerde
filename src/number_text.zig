//! The integer that the text of a number has as its exact value, for the formats whose integer fields take a whole number
//! in any spelling (JSON, ZON); and the decimal digits of an integer as the writers put them out.
//!
//! The decision is made on the digits and the exponent of the text and never on a binary value, so no value is rounded:
//! `1.0000000000000001` has a fraction, `100000000000000000000.0` and `1e50` are exact whatever the width of `T`. A value
//! with a fraction left is `error.UnexpectedType`, one that does not fit `T` is `error.IntegerOverflow`.

const std = @import("std");

/// Writes the integer `value` in decimal, as `print("{d}", ...)` does. One whose magnitude 64 bits hold goes straight
/// into the writer's buffer where that has room: `print` reaches it through the format machinery and a `memcpy`.
pub fn writeDecimal(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const negative = value < 0;
    const magnitude = std.math.cast(u64, @abs(value)) orelse return writer.print("{d}", .{value});
    const digits: usize = if (magnitude == 0) 1 else @as(usize, std.math.log10_int(magnitude)) + 1;
    const len = digits + @intFromBool(negative);
    if (writer.buffer.len - writer.end < len) return writer.print("{d}", .{value});
    const out = writer.buffer[writer.end..][0..len];
    fillDigits(out[len - digits ..], magnitude);
    if (negative) out[0] = '-';
    writer.end += len;
}

/// Writes the decimal digits of `value` to `out`, which is as long as they are.
pub fn fillDigits(out: []u8, value: anytype) void {
    var rest = value;
    var at = out.len;
    while (rest >= 100) : (rest /= 100) {
        at -= 2;
        out[at..][0..2].* = std.fmt.digits2(@intCast(rest % 100));
    }
    if (rest >= 10) {
        out[at - 2 ..][0..2].* = std.fmt.digits2(@intCast(rest));
    } else out[at - 1] = @intCast('0' + rest);
}

/// The decimal digits of the widest value `T` holds, plus a margin of one: a text that has more digits (after its trailing
/// zeros are moved into the exponent) cannot fit, so it is refused before any buffer of that many digits is built. The
/// exact bound is `std.fmt.parseInt`'s.
fn digitCap(comptime T: type) comptime_int {
    return @as(comptime_int, @typeInfo(T).int.bits) * 30103 / 100000 + 2;
}

/// The integer of a decimal number's text: `negative`, then digits with `_` skipped (ZON writes them), at most one point
/// (a leading or a trailing point is allowed), and an optional exponent `e` or `E` with an optional sign. `text` has been
/// accepted by the format's own scanner and has no sign. A trailing zero of the digits moves into the exponent, and the
/// exponent saturates at a value no text can reach by its fraction digits, so a long exponent costs nothing.
pub fn integerFromDecimal(comptime T: type, negative: bool, text: []const u8) !T {
    const max_digits = digitCap(T);
    // The text `parseInt` reads: the sign, the significant digits that fit, then the zeros of the scale.
    var digits: [max_digits + 1]u8 = undefined;
    if (negative) digits[0] = '-';
    const sign_length: usize = @intFromBool(negative);
    const significant = digits[sign_length..][0..max_digits];
    var stored: usize = 0;
    // Significant digits so far, whether or not they fit in `significant`, and zeros after the last of them.
    var count: usize = 0;
    var pending_zeros: usize = 0;
    var fraction_digits: i64 = 0;
    var at: usize = 0;
    var in_fraction = false;
    while (at < text.len and text[at] != 'e' and text[at] != 'E') : (at += 1) {
        const c = text[at];
        if (c == '_') continue;
        if (c == '.') {
            in_fraction = true;
            continue;
        }
        if (in_fraction) fraction_digits += 1;
        if (c == '0') {
            if (count != 0) pending_zeros += 1;
            continue;
        }
        // A digit that is not zero: the zeros before it are significant.
        const zeros = @min(pending_zeros, max_digits - stored);
        @memset(significant[stored..][0..zeros], '0');
        stored += zeros;
        if (stored < max_digits) {
            significant[stored] = c;
            stored += 1;
        }
        count += pending_zeros + 1;
        pending_zeros = 0;
    }
    if (count == 0) return 0;
    var exponent: i64 = 0;
    if (at < text.len) {
        at += 1;
        exponent = saturatingExponent(text[at..]);
    }
    const scale = exponent - fraction_digits + @as(i64, @intCast(pending_zeros));
    if (scale < 0) return error.UnexpectedType;
    if (@as(i64, @intCast(count)) + scale > max_digits - 1) return error.IntegerOverflow;
    const length = sign_length + stored + @as(usize, @intCast(scale));
    @memset(digits[sign_length + stored .. length], '0');
    return std.fmt.parseInt(T, digits[0..length], 10) catch |err| switch (err) {
        error.Overflow => error.IntegerOverflow,
        error.InvalidCharacter => error.InvalidNumber,
    };
}

/// A JSON number's text taken apart: its sign, the digits before and after the point, and its exponent (saturated as
/// `integerFromDecimal` does).
const Decimal = struct {
    negative: bool,
    whole: []const u8,
    fraction: []const u8,
    exponent: i64,

    /// `text` is a number the JSON scanner accepted.
    fn of(text: []const u8) Decimal {
        var at: usize = 0;
        const negative = text.len != 0 and text[0] == '-';
        if (negative) at = 1;
        const whole_start = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        const whole = text[whole_start..at];
        var fraction: []const u8 = &.{};
        if (at < text.len and text[at] == '.') {
            at += 1;
            const fraction_start = at;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
            fraction = text[fraction_start..at];
        }
        var exponent: i64 = 0;
        if (at < text.len and (text[at] == 'e' or text[at] == 'E')) exponent = saturatingExponent(text[at + 1 ..]);
        return .{ .negative = negative, .whole = whole, .fraction = fraction, .exponent = exponent };
    }

    /// The digit `index` of the whole part followed by the fraction.
    fn digit(self: Decimal, index: usize) u8 {
        return if (index < self.whole.len) self.whole[index] else self.fraction[index - self.whole.len];
    }

    fn digitCount(self: Decimal) usize {
        return self.whole.len + self.fraction.len;
    }

    /// The digits without the zeros at both ends, and the decimal exponent of the number written as `0.digits * 10^scale`:
    /// null for a zero.
    fn significant(self: Decimal) ?struct { start: usize, end: usize, scale: i64 } {
        const count = self.digitCount();
        var start: usize = 0;
        while (start < count and self.digit(start) == '0') start += 1;
        if (start == count) return null;
        var end = count;
        while (self.digit(end - 1) == '0') end -= 1;
        return .{ .start = start, .end = end, .scale = self.exponent + @as(i64, @intCast(self.whole.len)) - @as(i64, @intCast(start)) };
    }
};

/// Whether two JSON number texts have the same exact decimal value, whatever their spelling: `1e2`, `100` and `100.0` are
/// one value, and so are `0`, `-0` and `0.0e5`. It allocates nothing and reads each text once. The exponent saturates as
/// in `integerFromDecimal`, so a long exponent costs nothing. Both texts are numbers the JSON scanner accepted.
pub fn sameDecimalValue(a: []const u8, b: []const u8) bool {
    const x = Decimal.of(a);
    const y = Decimal.of(b);
    const p = x.significant() orelse return y.significant() == null;
    const q = y.significant() orelse return false;
    if (x.negative != y.negative or p.scale != q.scale or p.end - p.start != q.end - q.start) return false;
    for (0..p.end - p.start) |offset| {
        if (x.digit(p.start + offset) != y.digit(q.start + offset)) return false;
    }
    return true;
}

/// The value of an exponent's text, `[+-]?digits` with `_` skipped, saturated at 2^50.
pub fn saturatingExponent(text: []const u8) i64 {
    const cap = 1 << 50;
    var at: usize = 0;
    var negative = false;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) {
        negative = text[at] == '-';
        at += 1;
    }
    var value: i64 = 0;
    while (at < text.len) : (at += 1) {
        if (text[at] == '_') continue;
        value = @min(value * 10 + (text[at] - '0'), cap);
    }
    return if (negative) -value else value;
}

/// The integer of a hexadecimal float's text (`0x1.8p3`, without the sign, `_` allowed): the hex digits are a mantissa and
/// `p` is a power of two, so the value is the mantissa's odd part times a power of two and the test is exact in base 2,
/// whatever the number of digits. The value is whole when the mantissa's trailing zero bits cover the negative exponent.
pub fn integerFromHexFloat(comptime T: type, negative: bool, text: []const u8) !T {
    const bits: comptime_int = @typeInfo(T).int.bits;
    // The text after `0x`.
    var at: usize = 2;
    // The digits from the first that is not zero: how many, the bit length of that first digit, the position and the trailing
    // zero bits of the last digit that is not zero.
    var digits_seen: usize = 0;
    var first_bits: usize = 0;
    var last_index: usize = 0;
    var last_zero_bits: usize = 0;
    var fraction_digits: i64 = 0;
    var in_fraction = false;
    while (at < text.len and text[at] != 'p' and text[at] != 'P') : (at += 1) {
        const c = text[at];
        if (c == '_') continue;
        if (c == '.') {
            in_fraction = true;
            continue;
        }
        if (in_fraction) fraction_digits += 1;
        const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidNumber;
        if (digits_seen == 0 and digit == 0) continue;
        if (digits_seen == 0) first_bits = @as(usize, std.math.log2_int(u8, digit)) + 1;
        if (digit != 0) {
            last_index = digits_seen;
            last_zero_bits = @ctz(digit);
        }
        digits_seen += 1;
    }
    if (digits_seen == 0) return 0;
    var exponent: i64 = 0;
    if (at < text.len) exponent = saturatingExponent(text[at + 1 ..]);
    // The odd part of the mantissa has `odd_bits` bits; the value is that odd part shifted left by `shift`.
    const odd_bits: i64 = @intCast(4 * last_index + first_bits - last_zero_bits);
    const shift = exponent - 4 * fraction_digits + @as(i64, @intCast(4 * (digits_seen - 1 - last_index) + last_zero_bits));
    if (shift < 0) return error.UnexpectedType;
    // `bits + 1` holds the magnitude of the smallest signed value.
    if (odd_bits + shift > bits + 1) return error.IntegerOverflow;
    // The mantissa has at most `odd_bits + 3` bits before its trailing zero bits are dropped, and a digit is a `u8`.
    const Wide = @Int(.unsigned, @max(bits + 4, 8));
    var mantissa: Wide = 0;
    var index: usize = 0;
    var position: usize = 2;
    var started = false;
    while (index <= last_index) : (position += 1) {
        const c = text[position];
        if (c == '_' or c == '.') continue;
        const digit = std.fmt.charToDigit(c, 16) catch unreachable;
        if (!started and digit == 0) continue;
        started = true;
        mantissa = mantissa * 16 + digit;
        index += 1;
    }
    const magnitude: Wide = (mantissa >> @intCast(last_zero_bits)) << @intCast(shift);
    const Signed = @Int(.signed, @bitSizeOf(Wide) + 1);
    const signed: Signed = if (negative) -@as(Signed, @intCast(magnitude)) else @as(Signed, @intCast(magnitude));
    return std.math.cast(T, signed) orelse error.IntegerOverflow;
}

test "sameDecimalValue compares by exact decimal value" {
    const same = [_][2][]const u8{
        .{ "1", "1.0" },
        .{ "100", "1e2" },
        .{ "100", "1E+2" },
        .{ "0.1", "1e-1" },
        .{ "0.1", "0.10" },
        .{ "-5", "-5.000" },
        .{ "0", "-0" },
        .{ "0", "0.0e5" },
        .{ "0e0", "-0.000" },
        .{ "295147905179352830000", "2.9514790517935283e20" },
        .{ "1000000000000000000000000000000", "1e+30" },
        .{ "12300e-2", "123" },
        .{ "0.000000000000000000000000001", "1e-27" },
    };
    for (same) |pair| {
        try std.testing.expect(sameDecimalValue(pair[0], pair[1]));
        try std.testing.expect(sameDecimalValue(pair[1], pair[0]));
    }
    const different = [_][2][]const u8{
        .{ "1", "-1" },
        .{ "1", "10" },
        .{ "9007199254740993", "9007199254740992" },
        .{ "1152921504606846976", "1152921504606847000" },
        .{ "333333333.33333329", "333333333.3333333" },
        .{ "0", "1e-400" },
        .{ "1e400", "1e401" },
        .{ "1", "1.0000000000000001" },
        .{ "10", "1" },
        .{ "123", "1234" },
        .{ "-0.5", "0.5" },
    };
    for (different) |pair| {
        try std.testing.expect(!sameDecimalValue(pair[0], pair[1]));
        try std.testing.expect(!sameDecimalValue(pair[1], pair[0]));
    }
}
