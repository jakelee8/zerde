//! Floats that the text formats write.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

/// Writes `value` in a struct field and in an untagged union, and reads both back with the same bits.
fn expectZonWide(comptime T: type, value: T) !void {
    const Bits = @Int(.unsigned, @bitSizeOf(T));
    const Untagged = union(enum) {
        float: T,
        text: []const u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Doc = struct { plain: T, bare: Untagged };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.zon, &out.writer, Doc{ .plain = value, .bare = .{ .float = value } });
    const back = try zerde.zon.parseSlice(Doc, allocator, out.written());
    defer zerde.free(allocator, back);
    try std.testing.expectEqual(@as(Bits, @bitCast(value)), @as(Bits, @bitCast(back.plain)));
    try std.testing.expectEqual(@as(Bits, @bitCast(value)), @as(Bits, @bitCast(back.bare.float)));
}

test "ZON writes every f80 and f128 so that it reads back" {
    inline for (.{ f80, f128 }) |T| {
        const max = std.math.floatMax(T);
        const tiny = std.math.floatTrueMin(T);
        for ([_]T{ max, -max, tiny, -tiny, std.math.floatMin(T), 1e4000, 1e-4000, 1e400, 1.5, -0.0, 0, std.math.inf(T) }) |value| {
            try expectZonWide(T, value);
        }
    }
}

test "a comptime_float is written as the f64 it rounds to" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const value: comptime_float = 0.1;
    try zerde.serialize(zerde.json, &out.writer, value);
    try zerde.serialize(zerde.zon, &out.writer, value);
    try std.testing.expectEqualStrings("0.10.1", out.written());
}
