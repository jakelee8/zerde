//! What the tests of the limits share.

const std = @import("std");
const zerde = @import("zerde");
pub const allocator = std.testing.allocator;

pub fn encode(comptime Target: type, value: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(Target, &out.writer, value, .{ .bytes = .list }, .{});
    return out;
}

pub fn read(comptime Target: type, comptime T: type, input: []const u8, comptime limits: zerde.Limits) !void {
    // One type of config for every limit, so that each reader is compiled once and not once for each value.
    const config: Target.ReadConfig = .{ .limits = limits };
    const got = try zerde.parseSliceWith(Target, T, allocator, input, .{ .bytes = .list }, config);
    zerde.free(allocator, got);
}

/// `input` is read with the limit `at`, and refused with `below`, which is one less.
pub fn expectAt(comptime Target: type, comptime T: type, input: []const u8, comptime at: zerde.Limits, comptime below: zerde.Limits, expected: anyerror) !void {
    try read(Target, T, input, at);
    try std.testing.expectError(expected, read(Target, T, input, below));
}

pub const Format = struct {
    format: type,
    /// The containers open at once, the items, and the error of one container too many, in the encoded `Doc`.
    depth: usize,
    items: usize,
    too_deep: anyerror,
    bytes: usize,
};

/// Three containers, the keys `name` and `list`, and a text of five bytes. The binary format writes no key, and bounds its
/// arrays alone.
pub const formats = [_]Format{
    .{ .format = zerde.json, .depth = 3, .items = 8, .bytes = 31, .too_deep = error.JsonNestingTooDeep },
    .{ .format = zerde.cbor, .depth = 3, .items = 8, .bytes = 22, .too_deep = error.CborNestingTooDeep },
    .{ .format = zerde.msgpack, .depth = 3, .items = 8, .bytes = 21, .too_deep = error.MsgpackNestingTooDeep },
    .{ .format = zerde.bson, .depth = 3, .items = 8, .bytes = 54, .too_deep = error.BsonNestingTooDeep },
    .{ .format = zerde.toml, .depth = 3, .items = 8, .bytes = 31, .too_deep = error.TomlNestingTooDeep },
    .{ .format = zerde.yaml, .depth = 3, .items = 8, .bytes = 30, .too_deep = error.YamlNestingTooDeep },
    .{ .format = zerde.zon, .depth = 3, .items = 8, .bytes = 32, .too_deep = error.ZonNestingTooDeep },
    .{ .format = zerde.bin, .depth = 2, .items = 6, .bytes = 10, .too_deep = error.BinaryNestingTooDeep },
};

pub const Doc = struct { name: []const u8, list: []const []const u32 };
pub const doc: Doc = .{ .name = "Ada42", .list = &.{&.{ 1, 2 }} };
