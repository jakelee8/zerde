//! Types and helpers that both files of untagged union tests use.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

pub const Num2 = union(enum) {
    integer: i64,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

pub const IntOnly = union(enum) {
    integer: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

pub const U8OrFloat = union(enum) {
    integer: u8,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

pub const Scalar = union(enum) {
    none: void,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

pub const Member = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    pub const serde = .{ .union_repr = .untagged };
};

pub const Item = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    object: zerde.SortedMap(Member),
    pub const serde = .{ .union_repr = .untagged };
};

pub const Items = zerde.SortedMap(Item);

pub const Json = union(enum) {
    none: void,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    array: []const Json,
    object: zerde.SortedMap(Json),
    pub const serde = .{ .union_repr = .untagged };
};

pub const TextOrBlob = union(enum) {
    text: []const u8,
    blob: zerde.ByteString,
    pub const serde = .{ .union_repr = .untagged };
};

pub const Mode = enum { fast, slow };

pub fn cborBytes(value: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, format_cfg);
    return out;
}

pub const det = .{ .deterministic = true };

pub const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };

pub fn readJson(comptime T: type, comptime read_cfg: anytype, input: []const u8) !T {
    return zerde.parseSliceWith(zerde.json, T, allocator, input, .{}, read_cfg);
}

pub fn readCbor(comptime T: type, comptime read_cfg: anytype, input: []const u8) !T {
    return zerde.cbor.parseSliceWith(T, allocator, input, .{}, read_cfg);
}
