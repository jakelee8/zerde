//! `Timestamp`, an instant, with the calendar arithmetic and the RFC 3339 text that carries it where a format has no form of its
//! own for a time.

const std = @import("std");

const ns_per_s = std.time.ns_per_s;
const s_per_day = std.time.s_per_day;

/// The first and the last second of the years that the text has: 0000-01-01T00:00:00Z and 9999-12-31T23:59:59Z.
const first_text_second = daysFromCivil(0, 1, 1) * s_per_day;
const last_text_second = daysFromCivil(10_000, 1, 1) * s_per_day - 1;

/// An instant: the nanoseconds since 1970-01-01T00:00:00Z, without leap seconds. Every value is an instant; a form holds less
/// than the type does, and a write refuses what its form does not hold.
pub const Timestamp = struct {
    nanoseconds: i96,

    /// The longest text that `format` writes: `9999-12-31T23:59:59.999999999Z`.
    pub const max_text = 30;

    /// The longest text that a read takes: the digits of a fraction have no bound of their own, and 38 of them are more than
    /// any writer puts out.
    pub const max_read_text = 64;

    pub const Unit = enum { second, millisecond, microsecond };

    /// The start of the `unit` that holds the instant: what a write to a form of that unit takes. Stating it states the loss.
    pub fn floor(self: Timestamp, unit: Unit) Timestamp {
        const length: i96 = switch (unit) {
            .second => ns_per_s,
            .millisecond => std.time.ns_per_ms,
            .microsecond => std.time.ns_per_us,
        };
        return .{ .nanoseconds = self.nanoseconds -| @mod(self.nanoseconds, length) };
    }

    pub const Parts = struct { seconds: i64, nanoseconds: u30 };

    /// Seconds, rounded down, and the nanoseconds after them.
    pub fn split(self: Timestamp) error{TimestampOutOfRange}!Parts {
        return .{
            .seconds = std.math.cast(i64, @divFloor(self.nanoseconds, ns_per_s)) orelse return error.TimestampOutOfRange,
            .nanoseconds = @intCast(@mod(self.nanoseconds, ns_per_s)),
        };
    }

    /// The instant `nanoseconds` after `seconds`; a second or more of nanoseconds is refused.
    pub fn join(seconds: i64, nanoseconds: u32) error{InvalidTimestamp}!Timestamp {
        if (nanoseconds >= ns_per_s) return error.InvalidTimestamp;
        return .{ .nanoseconds = @as(i96, seconds) * ns_per_s + nanoseconds };
    }

    /// The instant of a floating-point number of seconds, to the nearest nanosecond.
    pub fn fromFloatSeconds(seconds: f64) error{ InvalidTimestamp, TimestampOutOfRange }!Timestamp {
        if (!std.math.isFinite(seconds)) return error.InvalidTimestamp;
        const whole = @floor(seconds);
        if (whole < -0x1p63 or whole >= 0x1p63) return error.TimestampOutOfRange;
        const fraction: i96 = @intFromFloat(@round((seconds - whole) * ns_per_s));
        return .{ .nanoseconds = @as(i96, @intFromFloat(whole)) * ns_per_s + fraction };
    }

    /// The RFC 3339 text of the instant, in UTC with `T` and `Z`, the fraction without zeros at its end and left out when it
    /// is zero, so one instant has one text. The years 0000 to 9999 have one.
    pub fn format(self: Timestamp, buffer: *[max_text]u8) error{TimestampOutOfRange}![]const u8 {
        const parts = try self.split();
        if (parts.seconds < first_text_second or parts.seconds > last_text_second) return error.TimestampOutOfRange;
        const date = civilFromDays(@divFloor(parts.seconds, s_per_day));
        const second_of_day: u32 = @intCast(@mod(parts.seconds, s_per_day));
        putTwo(buffer[0..2], date.year / 100);
        putTwo(buffer[2..4], date.year % 100);
        buffer[4] = '-';
        putTwo(buffer[5..7], date.month);
        buffer[7] = '-';
        putTwo(buffer[8..10], date.day);
        buffer[10] = 'T';
        putTwo(buffer[11..13], second_of_day / 3600);
        buffer[13] = ':';
        putTwo(buffer[14..16], second_of_day / 60 % 60);
        buffer[16] = ':';
        putTwo(buffer[17..19], second_of_day % 60);
        var end: usize = 19;
        if (parts.nanoseconds != 0) {
            buffer[end] = '.';
            var rest: u32 = parts.nanoseconds;
            var at: usize = end + 9;
            while (at > end) : (at -= 1) {
                buffer[at] = '0' + @as(u8, @intCast(rest % 10));
                rest /= 10;
            }
            end += 10;
            while (buffer[end - 1] == '0') end -= 1;
        }
        buffer[end] = 'Z';
        return buffer[0 .. end + 1];
    }

    /// The instant of an RFC 3339 text: any offset, `t` and `z` as well as `T` and `Z`, and a space for the `T`. A date that does
    /// not exist, a leap second and a text that is not of this form are `error.InvalidTimestamp`; a digit other than zero after
    /// the ninth of a fraction is `error.InexactTimestamp`.
    pub fn parse(text: []const u8) error{ InvalidTimestamp, InexactTimestamp }!Timestamp {
        if (text.len < 20 or text.len > max_read_text) return error.InvalidTimestamp;
        if (text[4] != '-' or text[7] != '-' or text[13] != ':' or text[16] != ':') return error.InvalidTimestamp;
        if (text[10] != 'T' and text[10] != 't' and text[10] != ' ') return error.InvalidTimestamp;
        const year = @as(u32, try two(text[0..2], 99)) * 100 + try two(text[2..4], 99);
        const month = try two(text[5..7], 12);
        const day = try two(text[8..10], 31);
        const hour = try two(text[11..13], 23);
        const minute = try two(text[14..16], 59);
        const second = try two(text[17..19], 59);
        if (month == 0 or day == 0 or day > daysInMonth(year, month)) return error.InvalidTimestamp;

        var at: usize = 19;
        var nanoseconds: u32 = 0;
        var inexact = false;
        if (text[at] == '.') {
            at += 1;
            var scale: u32 = ns_per_s / 10;
            const start = at;
            while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {
                nanoseconds += (text[at] - '0') * scale;
                if (scale == 0 and text[at] != '0') inexact = true;
                scale /= 10;
            }
            if (at == start) return error.InvalidTimestamp;
        }

        var seconds = daysFromCivil(year, month, day) * s_per_day + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
        const zone = text[at..];
        if (zone.len == 1) {
            if (zone[0] != 'Z' and zone[0] != 'z') return error.InvalidTimestamp;
        } else {
            if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return error.InvalidTimestamp;
            const offset = @as(i64, try two(zone[1..3], 23)) * 3600 + @as(i64, try two(zone[4..6], 59)) * 60;
            seconds -= if (zone[0] == '+') offset else -offset;
        }
        if (inexact) return error.InexactTimestamp;
        return .{ .nanoseconds = @as(i96, seconds) * ns_per_s + nanoseconds };
    }

    /// `parse` of the one text that `format` writes for an instant: any other spelling is `error.NonDeterministicEncoding`.
    pub fn parseStrict(text: []const u8) error{ InvalidTimestamp, InexactTimestamp, NonDeterministicEncoding }!Timestamp {
        if (text.len > max_text) return error.NonDeterministicEncoding;
        const value = try parse(text);
        var buffer: [max_text]u8 = undefined;
        const written = value.format(&buffer) catch return error.NonDeterministicEncoding;
        if (!std.mem.eql(u8, written, text)) return error.NonDeterministicEncoding;
        return value;
    }
};

fn putTwo(out: *[2]u8, value: u32) void {
    out[0] = '0' + @as(u8, @intCast(value / 10));
    out[1] = '0' + @as(u8, @intCast(value % 10));
}

/// Two digits that are at most `max`.
pub fn two(text: *const [2]u8, max: u8) error{InvalidTimestamp}!u8 {
    if (!std.ascii.isDigit(text[0]) or !std.ascii.isDigit(text[1])) return error.InvalidTimestamp;
    const value = (text[0] - '0') * 10 + (text[1] - '0');
    if (value > max) return error.InvalidTimestamp;
    return value;
}

/// The days of a month of the proleptic Gregorian calendar.
pub fn daysInMonth(year: u32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        else => unreachable,
    };
}

/// The days from 1970-01-01 to a date of the proleptic Gregorian calendar (Howard Hinnant's `days_from_civil`).
fn daysFromCivil(year: i64, month: u32, day: u32) i64 {
    const shifted = if (month <= 2) year - 1 else year;
    const era = @divFloor(shifted, 400);
    const year_of_era: u32 = @intCast(shifted - era * 400);
    const day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    const day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

const Date = struct { year: u32, month: u32, day: u32 };

/// The inverse of `daysFromCivil`, for a day of the years 0000 to 9999.
fn civilFromDays(days: i64) Date {
    const shifted = days + 719_468;
    const era = @divFloor(shifted, 146_097);
    const day_of_era: u32 = @intCast(shifted - era * 146_097);
    const year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    const day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    const shifted_month = (5 * day_of_year + 2) / 153;
    const month = if (shifted_month < 10) shifted_month + 3 else shifted_month - 9;
    return .{
        .year = @intCast(@as(i64, year_of_era) + era * 400 + @intFromBool(month <= 2)),
        .month = month,
        .day = day_of_year - (153 * shifted_month + 2) / 5 + 1,
    };
}
