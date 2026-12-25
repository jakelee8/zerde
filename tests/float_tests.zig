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

test "a comptime_float is written as its f64, in ZON as its f128, and canonical JSON refuses to round it" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.msgpack, &out.writer, @as(comptime_float, 0.5));
    try std.testing.expectEqualSlices(u8, "\xcb\x3f\xe0\x00\x00\x00\x00\x00\x00", out.written());

    out.clearRetainingCapacity();
    try zerde.serialize(zerde.zon, &out.writer, @as(comptime_float, 1e400));
    try std.testing.expectEqual(@as(f128, 1e400), try zerde.zon.parseSlice(f128, allocator, out.written()));

    const inexact: comptime_float = 0.1;
    try std.testing.expectError(error.InexactNumber, zerde.serializeWith(zerde.json, &out.writer, inexact, .{}, .{ .canonical = true }));
}
