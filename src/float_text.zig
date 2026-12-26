//! The float of a number text, correctly rounded, in every float type and for every reader.
//!
//! `std.fmt.parseFloat` is right for an `f32` or an `f64` whose text has no `_`, and only such a text goes to it. Else it has four faults:
//!
//! - Its decimal path takes the offset without the `_` for an index into the text, so it counts zeros inside the number as trailing ones.
//!   Some 80 bytes give a wrong value, stop a safe build and keep an unsafe one in a loop.
//! - Its short path rounds an `f16` tie up, and rounds twice for an `f80` whose digits pass 2^64.
//! - It shifts a decimal of up to 11,564 digits at most 60 bits at a time: `1e-4900` takes hundreds of thousands of digit steps.
//! - It rounds a hex text of more digits than the mantissa holds from too few bits, in every type.
//!
//! Here a decimal is `D * 10^e`. When a `T` holds both `D` and the power of ten exactly, one product or quotient of two floats is
//! the nearest `T`. Else it is one product or one division of integers, rounded once. A power near the end of the range has some 180 limbs,
//! so the cost of a short text is thousands of limb products.

const std = @import("std");
const big = std.math.big.int;
const Limb = std.math.big.Limb;
const number_text = @import("number_text.zig");

/// The digits that can decide how a text rounds: the longest midpoint between two `f128` has fewer. Digits after them only say that
/// the value lies above the digits kept.
const max_digits = 11564;

/// The `point` above which every `0.d * 10^point` with a digit `d` that is not zero is infinite as a `T`.
fn maxPoint(comptime T: type) comptime_int {
    return decimalExponent(std.math.floatExponentMax(T) + 1) + 1;
}

/// The `point` below which every one is zero: less than half of the smallest `T`.
fn minPoint(comptime T: type) comptime_int {
    return decimalExponent(std.math.floatExponentMin(T) - std.math.floatFractionalBits(T) - 1);
}

/// The whole number at or below `log10(2^exponent)`.
fn decimalExponent(comptime exponent: comptime_int) comptime_int {
    return @divFloor(exponent * 30103, 100_000);
}

/// One digit more than `max_digits` for the mark of the digits left out.
const max_power = max_digits + 1 - minPoint(f128);

/// The bits of the largest integer here: `max_digits + 1` digits, or `5^max_power`, with room for a quotient's bits.
const max_bits = (max_digits + 1) * 3322 / 1000 + 1 + 128;
const limb_bits = @bitSizeOf(Limb);
const max_limbs = max_bits / limb_bits + 2;

/// `text` as a `T`: a decimal number or a word, as `parseDecimal` takes it, or a whole number with the prefix `0o` or `0b`, or
/// a hex number with the prefix `0x` (with a point and a binary exponent after `p`).
pub fn parse(comptime T: type, text: []const u8) std.fmt.ParseFloatError!T {
    const negative, const unsigned = splitSign(text);
    if (unsigned.len > 2 and unsigned[0] == '0') {
        const digit_bits: ?u3 = switch (unsigned[1]) {
            'x', 'X' => 4,
            'o' => 3,
            'b' => 1,
            else => null,
        };
        if (digit_bits) |bits| {
            const magnitude = try parseBinary(Fixed(T), unsigned[2..], bits);
            return @floatCast(if (negative) -magnitude else magnitude);
        }
    }
    return parseDecimal(T, text);
}

/// `text` as a `T`: an optional sign, then digits with at most one point, a `_` only between two digits, and an optional exponent. Or a word
/// that `std.fmt.parseFloat` takes. A value too large for `T` is infinite and one too small is zero.
pub fn parseDecimal(comptime T: type, text: []const u8) std.fmt.ParseFloatError!T {
    return if (std.mem.indexOfScalar(u8, text, '_') == null) parsePlain(T, text) else nearest(T, text);
}

/// Whether `parseDecimal` takes `text` as a number, a word aside: the check of a parser that converts no number.
pub fn isDecimal(text: []const u8) bool {
    _, const unsigned = splitSign(text);
    return Decimal.of(false, unsigned) != null;
}

/// `parseDecimal` for a text whose grammar has no `_`, which std then reads right as an `f32` or an `f64`.
pub fn parsePlain(comptime T: type, text: []const u8) std.fmt.ParseFloatError!T {
    const F = Fixed(T);
    return if (F == f32 or F == f64) @floatCast(try std.fmt.parseFloat(F, text)) else nearest(T, text);
}

/// `parseDecimal` without std, but for a word.
fn nearest(comptime T: type, text: []const u8) std.fmt.ParseFloatError!T {
    const F = Fixed(T);
    const negative, const unsigned = splitSign(text);
    // A word, or a text that `parseFloat` refuses too.
    const decimal = Decimal.of(true, unsigned) orelse return @floatCast(try std.fmt.parseFloat(F, text));
    if (decimal.count == 0) return if (negative) -0.0 else 0.0;
    if (exact(F, decimal)) |magnitude| return @floatCast(if (negative) -magnitude else magnitude);

    const point = decimal.exponent + @as(i64, @intCast(decimal.count));
    const magnitude: F = if (point > comptime maxPoint(F)) std.math.inf(F) else if (point < comptime minPoint(F)) 0 else convert(F, decimal);
    return @floatCast(if (negative) -magnitude else magnitude);
}

/// `T` by its size: `parseFloat` does not take `c_longdouble`.
fn Fixed(comptime T: type) type {
    return std.meta.Float(@bitSizeOf(T));
}

/// Whether a `-` starts `text`, and the text after a sign.
fn splitSign(text: []const u8) struct { bool, []const u8 } {
    const signed = text.len != 0 and (text[0] == '-' or text[0] == '+');
    return .{ signed and text[0] == '-', text[@intFromBool(signed)..] };
}

/// Whether the `_` at `at` stands between two digits of the base.
fn separates(text: []const u8, at: usize, base: u8) bool {
    return at != 0 and at + 1 != text.len and isDigitOf(text[at - 1], base) and isDigitOf(text[at + 1], base);
}

fn isDigitOf(c: u8, base: u8) bool {
    _ = std.fmt.charToDigit(c, base) catch return false;
    return true;
}

/// The number whose digits of `digit_bits` bits each are in `text`. A hex number can have a point, and a binary exponent after `p`.
fn parseBinary(comptime T: type, text: []const u8, digit_bits: u3) std.fmt.ParseFloatError!T {
    const base = @as(u8, 1) << digit_bits;
    var mantissa: u128 = 0;
    var inexact = false;
    var exponent: i64 = 0;
    var in_fraction = false;
    var any = false;
    var at: usize = 0;
    while (at < text.len and (base != 16 or std.ascii.toLower(text[at]) != 'p')) : (at += 1) {
        if (text[at] == '_') {
            if (!separates(text, at, base)) return error.InvalidCharacter;
            continue;
        }
        if (text[at] == '.' and base == 16) {
            if (in_fraction) return error.InvalidCharacter;
            in_fraction = true;
            continue;
        }
        const digit = try std.fmt.charToDigit(text[at], base);
        any = true;
        if (in_fraction) exponent -= digit_bits;
        if (mantissa >> 120 == 0) {
            mantissa = mantissa << digit_bits | digit;
        } else {
            // More bits than any float holds: the digit only says whether the value lies above them.
            inexact = inexact or digit != 0;
            exponent += digit_bits;
        }
    }
    if (!any) return error.InvalidCharacter;
    if (at < text.len) {
        if (!validExponent(text[at + 1 ..])) return error.InvalidCharacter;
        exponent += number_text.saturatingExponent(text[at + 1 ..]);
    }
    if (mantissa == 0 or exponent < -20_000) return 0;
    if (exponent > 20_000) return std.math.inf(T);
    return round(T, mantissa, inexact, exponent);
}

/// Whether `text` is an optional sign and digits, with a `_` only between two of them.
fn validExponent(text: []const u8) bool {
    _, const digits = splitSign(text);
    if (digits.len == 0) return false;
    for (digits, 0..) |c, at| if (!std.ascii.isDigit(c) and (c != '_' or !separates(digits, at, 10))) return false;
    return true;
}

/// The significant digits of a decimal text, without the zeros at both ends, and the exponent of the last one.
const Decimal = struct {
    /// The text from the first significant digit to the last, with any point and `_` between them.
    digits: []const u8,
    count: usize,
    exponent: i64,

    /// Null for a text that is no decimal number, such as `inf`.
    fn of(comptime counting: bool, text: []const u8) ?Decimal {
        var any = false;
        var first: ?usize = null;
        var last: usize = 0;
        var count: usize = 0;
        var pending_zeros: usize = 0;
        var fraction_digits: i64 = 0;
        var in_fraction = false;
        var at: usize = 0;
        while (at < text.len) : (at += 1) switch (text[at]) {
            '0'...'9' => |c| {
                any = true;
                if (!counting) continue;
                if (in_fraction) fraction_digits += 1;
                if (c == '0') {
                    if (first != null) pending_zeros += 1;
                    continue;
                }
                if (first == null) first = at;
                last = at;
                count += pending_zeros + 1;
                pending_zeros = 0;
            },
            '_' => if (!separates(text, at, 10)) return null,
            '.' => {
                if (in_fraction) return null;
                in_fraction = true;
            },
            'e', 'E' => break,
            else => return null,
        };
        if (!any or (at < text.len and !validExponent(text[at + 1 ..]))) return null;
        if (!counting) return .{ .digits = &.{}, .count = 0, .exponent = 0 };
        const exponent = if (at < text.len) number_text.saturatingExponent(text[at + 1 ..]) else 0;
        return .{
            .digits = if (first) |start| text[start .. last + 1] else &.{},
            .count = count,
            .exponent = exponent - fraction_digits + @as(i64, @intCast(pending_zeros)),
        };
    }
};

/// The powers of ten that a `T` holds exactly: those whose power of five fits its mantissa.
fn exactPowers(comptime T: type) []const T {
    comptime {
        var powers: []const T = &.{1};
        var five: comptime_int = 5;
        while (five < 1 << std.math.floatFractionalBits(T) + 1) : (five *= 5) {
            powers = powers ++ &[_]T{five * (1 << powers.len)};
        }
        return powers;
    }
}

/// The value when a `T` holds the digits and the power of ten exactly, so that IEEE 754 rounds their product or quotient once.
fn exact(comptime T: type, decimal: Decimal) ?T {
    const powers = comptime exactPowers(T);
    // The most decimal digits of which every integer fits the mantissa.
    const digits_max = comptime std.math.log10_int(@as(u128, 1) << std.math.floatFractionalBits(T) + 1);
    if (decimal.count > digits_max or @abs(decimal.exponent) >= powers.len) return null;
    var digits: u128 = 0;
    for (decimal.digits) |c| {
        if (std.ascii.isDigit(c)) digits = digits * 10 + (c - '0');
    }
    const whole: T = @floatFromInt(digits);
    const power = powers[@intCast(@abs(decimal.exponent))];
    return if (decimal.exponent < 0) whole / power else whole * power;
}

/// Not inline: its arrays of limbs are some 40 KiB, which a caller that recurses, such as a read of a `Value`, would hold once
/// for each level.
noinline fn convert(comptime T: type, decimal: Decimal) T {
    var digit_limbs: [max_limbs]Limb = undefined;
    const kept = @min(decimal.count, max_digits);
    const marked = decimal.count > max_digits;
    const digits = digitsInteger(&digit_limbs, decimal.digits, kept, marked);
    const exponent = decimal.exponent + @as(i64, @intCast(decimal.count - kept)) - @intFromBool(marked);

    var power_limbs: [2][max_limbs]Limb = undefined;
    const power = powerOfFive(&power_limbs[0], &power_limbs[1], @intCast(@abs(exponent)));

    var value_limbs: [max_limbs]Limb = undefined;
    var value: big.Mutable = .{ .limbs = &value_limbs, .len = 1, .positive = true };
    // A quotient or a product cut to this many bits still has a rounding bit, and what is cut off is said by `inexact`.
    const wanted = std.math.floatMantissaBits(T) + 4;
    if (exponent >= 0) {
        value.mulNoAlias(digits, power, null);
        const bits = value.toConst().bitCountAbs();
        const cut = bits -| wanted;
        const inexact = trailingZeros(value.toConst()) < cut;
        value.shiftRight(value.toConst(), cut);
        return round(T, value.toConst().toInt(u128) catch unreachable, inexact, exponent + @as(i64, @intCast(cut)));
    }

    const shift = @as(i64, @intCast(power.bitCountAbs() + wanted)) - @as(i64, @intCast(digits.bitCountAbs()));
    var inexact = false;
    if (shift >= 0) {
        value.shiftLeft(digits, @intCast(shift));
    } else {
        inexact = trailingZeros(digits) < -shift;
        value.shiftRight(digits, @intCast(-shift));
    }
    var quotient_limbs: [max_limbs]Limb = undefined;
    var quotient: big.Mutable = .{ .limbs = &quotient_limbs, .len = 1, .positive = true };
    var rest_limbs: [max_limbs]Limb = undefined;
    var rest: big.Mutable = .{ .limbs = &rest_limbs, .len = 1, .positive = true };
    var work: [2 * max_limbs + 4]Limb = undefined;
    quotient.divTrunc(&rest, value.toConst(), power, &work);
    inexact = inexact or !rest.toConst().eqlZero();
    return round(T, quotient.toConst().toInt(u128) catch unreachable, inexact, exponent - shift);
}

/// The first `count` digits of `text` as an integer, with a digit 1 after them when `marked`.
fn digitsInteger(limbs: *[max_limbs]Limb, text: []const u8, count: usize, marked: bool) big.Const {
    const chunk_digits = if (limb_bits == 64) 19 else 9;
    var len: usize = 0;
    var chunk: Limb = 0;
    var scale: Limb = 1;
    var in_chunk: usize = 0;
    var taken: usize = 0;
    var at: usize = 0;
    const total = count + @intFromBool(marked);
    while (taken < total) {
        const digit: Limb = if (taken == count) 1 else digit: {
            defer at += 1;
            if (!std.ascii.isDigit(text[at])) continue;
            break :digit text[at] - '0';
        };
        taken += 1;
        chunk = chunk * 10 + digit;
        scale *= 10;
        in_chunk += 1;
        if (in_chunk < chunk_digits and taken < total) continue;
        len = multiplyAdd(limbs, len, scale, chunk);
        chunk = 0;
        scale = 1;
        in_chunk = 0;
    }
    return .{ .limbs = limbs[0..len], .positive = true };
}

/// `5^exponent` in one of the two buffers, by repeated squaring. `big.Mutable.pow` asks for a third more room than the result takes.
fn powerOfFive(first: *[max_limbs]Limb, second: *[max_limbs]Limb, exponent: u15) big.Const {
    var from = first;
    var to = second;
    from[0] = 1;
    var len: usize = 1;
    var bit = 15 - @as(usize, @clz(exponent));
    while (bit != 0) {
        bit -= 1;
        var square: big.Mutable = .{ .limbs = to[0 .. 2 * len + 1], .len = 1, .positive = true };
        square.sqrNoAlias(.{ .limbs = from[0..len], .positive = true }, null);
        len = square.len;
        std.mem.swap(*[max_limbs]Limb, &from, &to);
        if (exponent >> @intCast(bit) & 1 == 1) len = multiplyAdd(from, len, 5, 0);
    }
    return .{ .limbs = from[0..len], .positive = true };
}

/// Makes the integer in `limbs[0..len]` `factor` times itself plus `term`, and returns its new length.
fn multiplyAdd(limbs: *[max_limbs]Limb, len: usize, factor: Limb, term: Limb) usize {
    const Double = @Int(.unsigned, 2 * limb_bits);
    var carry = term;
    for (limbs[0..len]) |*limb| {
        const product = @as(Double, limb.*) * factor + carry;
        limb.* = @truncate(product);
        carry = @intCast(product >> limb_bits);
    }
    if (carry == 0) return len;
    limbs[len] = carry;
    return len + 1;
}

fn trailingZeros(value: big.Const) usize {
    for (value.limbs, 0..) |limb, index| {
        if (limb != 0) return index * limb_bits + @ctz(limb);
    }
    return 0;
}

/// `(mantissa + d) * 2^exponent`, where `0 < d < 1` when `inexact` and else `d = 0`, rounded to the nearest `T`, ties to even. An inexact
/// mantissa has more bits than a `T` holds.
fn round(comptime T: type, mantissa: u128, inexact: bool, exponent: i64) T {
    const bits: i64 = 128 - @as(i64, @clz(mantissa));
    // The exponent of the last bit of the result, which stays put below the normal range.
    const precision = std.math.floatFractionalBits(T);
    const last = @max(exponent + bits - 1, std.math.floatExponentMin(T)) - precision;
    const cut = last - exponent;
    if (cut <= 0) return std.math.ldexp(@as(T, @floatFromInt(mantissa)), @intCast(exponent));
    if (cut > bits) return 0;
    const kept: u128 = if (cut == 128) 0 else mantissa >> @intCast(cut);
    const half = mantissa >> @intCast(cut - 1) & 1 == 1;
    const below = inexact or @ctz(mantissa) < cut - 1;
    const up = half and (below or kept & 1 == 1);
    return std.math.ldexp(@as(T, @floatFromInt(kept + @intFromBool(up))), @intCast(last));
}

/// `parse(T, text)` is the `T` nearest to the decimal `text`, ties to even: the exact value lies between the midpoints around it. The comparison
/// is of integers and uses no other conversion.
fn expectNearest(comptime T: type, text: []const u8) !void {
    const value = try parse(T, text);
    errdefer std.debug.print("{s} {s}: {x}\n", .{ @typeName(T), text[0..@min(text.len, 80)], value });
    const fraction = std.math.floatFractionalBits(T);
    const lowest = std.math.floatExponentMin(T) - fraction;
    const negative, const unsigned = splitSign(text);
    const decimal = Decimal.of(true, unsigned).?;
    if (decimal.count == 0) return std.testing.expectEqual(@as(T, 0), value);
    try std.testing.expectEqual(negative, std.math.signbit(value));

    // An exponent this far out leaves the range whatever the digits are, and its power of five is too large to compare.
    if (@abs(decimal.exponent) > 40_000) return std.testing.expectEqual(if (decimal.exponent > 0) std.math.inf(T) else 0, @abs(value));

    if (std.math.isInf(value)) {
        // At or above the midpoint after the largest finite value.
        try std.testing.expect(try orderOf(decimal, (@as(u128, 1) << fraction + 2) - 1, std.math.floatExponentMax(T) - fraction - 1) != .lt);
        return;
    }
    const split = std.math.frexp(@abs(value));
    const exponent = if (value == 0) lowest else @max(split.exponent - fraction - 1, lowest);
    const mantissa: u128 = @intFromFloat(std.math.ldexp(@abs(value), -exponent));
    const odd = mantissa & 1 == 1;
    const above = try orderOf(decimal, 2 * mantissa + 1, exponent - 1);
    try std.testing.expect(if (odd) above == .lt else above != .gt);
    if (mantissa == 0) return;
    // Below a power of two the values are twice as close, except at the end of the normal range.
    const closer = mantissa == @as(u128, 1) << fraction and exponent > lowest;
    const below = if (closer) try orderOf(decimal, 4 * mantissa - 1, exponent - 2) else try orderOf(decimal, 2 * mantissa - 1, exponent - 1);
    try std.testing.expect(if (odd) below == .gt else below != .lt);
}

/// `expectNearest` for `text`, and for the same number with a `_` between some of its digits.
fn expectNearestSeparated(comptime T: type, random: std.Random, text: []const u8) !void {
    try expectNearest(T, text);
    var buffer: [40_000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const often = random.uintAtMost(u8, 4);
    for (text, 0..) |c, at| {
        const between = std.ascii.isDigit(c) and at + 1 != text.len and std.ascii.isDigit(text[at + 1]);
        if (between and random.uintLessThan(u8, 4) < often) try writer.print("{c}_", .{c}) else try writer.writeByte(c);
    }
    try expectNearest(T, writer.buffered());
}

/// How the exact value of `decimal` compares with `mantissa * 2^exponent`.
fn orderOf(decimal: Decimal, mantissa: u128, exponent: i32) !std.math.Order {
    const allocator = std.testing.allocator;
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(allocator);
    for (decimal.digits) |c| if (std.ascii.isDigit(c)) try digits.append(allocator, c);
    var left: big.Managed = try .init(allocator);
    defer left.deinit();
    try left.setString(10, digits.items);
    var right: big.Managed = try .initSet(allocator, mantissa);
    defer right.deinit();
    // Each negative power goes to the other side.
    var power: big.Managed = try .init(allocator);
    defer power.deinit();
    var five: big.Managed = try .initSet(allocator, 5);
    defer five.deinit();
    try power.pow(&five, @intCast(@abs(decimal.exponent)));
    const scaled = if (decimal.exponent < 0) &right else &left;
    try scaled.mul(scaled, &power);
    const twos = decimal.exponent - exponent;
    const shifted = if (twos < 0) &right else &left;
    try shifted.shiftLeft(shifted, @intCast(@abs(twos)));
    return left.order(right);
}

test "a float is the nearest one, at the ends of the range and for every spelling" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        for ([_][]const u8{
            "0",                                                 "-0",                                               "0e9999",                                      "1e-4900",                                                                             "-1e-4900",
            "+1e4900",                                           "1e4932",                                           "1.18973149535723176508575932662800702e4932",  "1.2e4932",                                                                            "1e4933",
            "1.18973149535723176502126385303097021e4932",        "1.18973149535723176505351158982948866812506e4932", "3.3621031431120935062626778173217526e-4932",  "1e99999999999999999999",                                                              "3.64519953188247460252840593361941982e-4951",
            "1.82259976594123730126420296680970991e-4951",       "6.47517511943802511092443895822764655e-4966",      "3.23758755971901255546221947911382328e-4966", "3.23758755971901255546221947911382327e-4966",                                         "1e-4966",
            "9.9e-4966",                                         "1e-4967",                                          "1e-99999999999999999999",                     "0.000000000000000000000000000000000000000000000000000000000000000000000000000000001", "1_000_000.000_001e1_00",
            "123456789012345678901234567890123456789012345e200",
        }) |text| try expectNearest(T, text);
        try std.testing.expectEqual(std.math.inf(T), try parse(T, "inf"));
        // Digits between 2^64 and 2^65, which an `f80` does not hold.
        for ([_][]const u8{ "312359419379619.32563", "196992588451897.25433e-14", "18446744073709551617", "36893488147419103231e-3" }) |text| try expectNearest(T, text);
        // Faults of `std.fmt.parseFloat`: zeros and `_` that it counts wrongly, and ties of an `f16`.
        for ([_][]const u8{
            "0.0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0000000000000000000012345678901234569755", "0.0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0_0000000000000000012345678901234569505",
            "73_899_125_200_000.000_000_000_000_000_000_009e6",                                   "9_007_199_254_740_993.00000000001",
            "1.000000059604644775_39062500001",                                                   "1_0.37890625000000000001",
            "7450580596923828.125e-22",                                                           "0.0000008642673492431640625",
        }) |text| try expectNearest(T, text);
        // Around the powers of ten outside which every value is infinite or zero.
        inline for (.{ maxPoint(T), minPoint(T) }) |point| {
            inline for (.{ "0.1", "0.5", "0.999" }) |digits| {
                var buffer: [16]u8 = undefined;
                for ([_]i32{ -1, 0, 1, 2 }) |off| try expectNearest(T, try std.fmt.bufPrint(&buffer, "{s}e{d}", .{ digits, point + off }));
            }
        }
        for ([_][]const u8{ "1_000.5", "+1_000.5", "-1.", ".5", "1_0e+1_0", "1_0e-4_9_0_0" }) |text| try expectNearest(T, text);
        for ([_][]const u8{ "", "-", ".", "e5", "1x", "1e", "1e+", "1.2.3", "_1.5", "1_.5", "1._5", "1.5_", "1__0.5", "1.5_e1", "1.5e_1", "1.5e1_", "1.5e1__0", "0x", "0xg", "0x1.2.3", "0x1p", "0b2", "0o8", "0x_1", "0x1_", "0x1__0", "0b1_", "0b1.1", "0b1.", "0o1p3" }) |text| {
            try std.testing.expectError(error.InvalidCharacter, parse(T, text));
        }
    }
}

test "a float is the nearest one, for random digits, midpoints and their neighbours" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buffer: [17_000]u8 = undefined;
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        const fraction = std.math.floatFractionalBits(T);
        const lowest = std.math.floatExponentMin(T) - fraction;
        const highest = std.math.floatExponentMax(T);
        for (0..400) |_| {
            var writer: std.Io.Writer = .fixed(&buffer);
            for (0..random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 20) == 0) 2000 else 60)) |index| {
                if (index == 1) try writer.writeByte('.');
                try writer.writeByte('0' + random.uintLessThan(u8, 10));
            }
            try writer.print("e{d}", .{random.intRangeAtMost(i32, @divTrunc(lowest * 31, 100) - 10, @divTrunc(highest * 31, 100) + 5)});
            try expectNearestSeparated(T, random, writer.buffered());
        }
        // Digits and exponents around the ends of what `exact` takes.
        for (0..4000) |_| {
            var writer: std.Io.Writer = .fixed(&buffer);
            try writer.writeByte('1' + random.uintLessThan(u8, 9));
            for (0..random.intRangeAtMost(usize, 15, 36)) |_| try writer.writeByte('0' + random.uintLessThan(u8, 10));
            try writer.print("e{d}", .{random.intRangeAtMost(i32, -52, 52)});
            try expectNearestSeparated(T, random, writer.buffered());
        }
        // The exact decimal text of the midpoint after a random value, then the same text just below and just above it.
        for (0..60) |round_index| {
            const mantissa: u128 = (@as(u128, 1) << fraction) | random.uintLessThan(u128, @as(u128, 1) << fraction);
            const limit: i32 = if (round_index % 6 == 0) lowest - 1 else @max(lowest - 1, -200);
            const exponent = random.intRangeAtMost(i32, limit, if (round_index % 6 == 0) limit + 10 else @min(highest - fraction - 1, 200));
            var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
            try writeExact(&writer, 2 * mantissa + 1, exponent);
            const middle = writer.buffered();
            try expectNearestSeparated(T, random, middle);
            buffer[middle.len] = '1';
            try expectNearestSeparated(T, random, buffer[0 .. middle.len + 1]);
            // The last digit of a midpoint below one is 5, so 4 in its place is just below.
            if (exponent < 0) {
                buffer[middle.len - 1] -= 1;
                try expectNearestSeparated(T, random, buffer[0..middle.len]);
            }
        }
    }
}

/// `mantissa * 2^exponent` in all its digits, with a point.
fn writeExact(writer: *std.Io.Writer, mantissa: u128, exponent: i32) !void {
    const allocator = std.testing.allocator;
    var value: big.Managed = try .initSet(allocator, mantissa);
    defer value.deinit();
    if (exponent >= 0) {
        try value.shiftLeft(&value, @intCast(exponent));
        const text = try value.toString(allocator, 10, .lower);
        defer allocator.free(text);
        return writer.print("{s}.0", .{text});
    }
    // `m / 2^k` is `m * 5^k / 10^k`.
    const places: u32 = @intCast(-exponent);
    var five: big.Managed = try .initSet(allocator, 5);
    defer five.deinit();
    var power: big.Managed = try .init(allocator);
    defer power.deinit();
    try power.pow(&five, places);
    var product: big.Managed = try .init(allocator);
    defer product.deinit();
    try product.mul(&value, &power);
    const text = try product.toString(allocator, 10, .lower);
    defer allocator.free(text);
    const whole = text.len -| places;
    try writer.print("{s}.", .{if (whole == 0) "0" else text[0..whole]});
    try writer.splatByteAll('0', places -| text.len);
    try writer.writeAll(text[whole..]);
}

test "a float drops only digits that cannot change it" {
    // More digits than are kept, zeros and then a last one that decides a tie: 2^113 + 1 is halfway between two `f128`.
    var text: [max_digits + 40]u8 = undefined;
    const tie = "10384593717069655257060992658440193";
    @memset(&text, '0');
    @memcpy(text[0..tie.len], tie);
    text[tie.len] = '.';
    try std.testing.expectEqual(@as(f128, 0x1p113), try parse(f128, &text));
    text[text.len - 1] = '1';
    try std.testing.expectEqual(@as(f128, 0x1p113) + 2, try parse(f128, &text));
}

test "a number in a base that is a power of two is rounded once, in every float type" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        inline for (.{
            .{ "0x10", 16 },      .{ "0o17", 15 },        .{ "0b101", 5 },         .{ "-0x1_0", -16 }, .{ "0x1.8p3", 12 },
            .{ "0X.8P-1", 0.25 }, .{ "0x0p99999999", 0 }, .{ "0x1p-99999999", 0 },
        }) |case| try std.testing.expectEqual(@as(T, case[1]), try parse(T, case[0]));
        try std.testing.expectEqual(std.math.inf(T), try parse(T, "0x1p99999"));
        // Below, at and above the middle between zero and the smallest value.
        const smallest = std.math.floatTrueMin(T);
        const middle = std.math.floatExponentMin(T) - std.math.floatFractionalBits(T) - 1;
        var buffer: [80]u8 = undefined;
        try std.testing.expectEqual(@as(T, 0), try parse(T, try std.fmt.bufPrint(&buffer, "0x1p{d}", .{middle})));
        try std.testing.expectEqual(smallest, try parse(T, try std.fmt.bufPrint(&buffer, "0x1.00000000000000000000000000000000000001p{d}", .{middle})));
        try std.testing.expectEqual(2 * smallest, try parse(T, try std.fmt.bufPrint(&buffer, "0x3p{d}", .{middle})));
    }
    // More digits than a mantissa holds, against the integer of the same digits.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var value: big.Managed = try .init(std.testing.allocator);
    defer value.deinit();
    for (0..2000) |_| {
        var buffer: [66]u8 = undefined;
        const len = 2 + random.intRangeAtMost(usize, 1, 64);
        @memcpy(buffer[0..2], "0x");
        for (buffer[2..len]) |*digit| digit.* = std.fmt.digitToChar(random.uintLessThan(u8, if (random.boolean()) 16 else 1), .lower);
        try value.setString(16, buffer[2..len]);
        inline for (.{ f64, f80, f128 }) |T| {
            try std.testing.expectEqual(value.toConst().toFloat(T, .nearest_even)[0], try parse(T, buffer[0..len]));
        }
    }
}
