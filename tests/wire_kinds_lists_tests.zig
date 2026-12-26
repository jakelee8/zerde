//! `wire_kinds_support.zig` for the containers of values: a list, an array, an optional and a sorted map.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("wire_kinds_support.zig");
const checkHolder = support.checkHolder;
const check = support.check;
const cbor = zerde.cbor;
const raw_item = support.raw_item;

test "every kind in a list" {
    try checkHolder(.list);
}

test "every kind in an array" {
    try checkHolder(.array);
}

test "every kind in an optional" {
    try checkHolder(.optional);
}

test "every kind in a sorted map" {
    try checkHolder(.map);
}

test "bytes and a Raw of many keys, at the root of each container" {
    try check(zerde.SortedMap(cbor.Raw), .{});
    try check([]const cbor.Raw, .{});
    try check(zerde.SortedMap(zerde.ByteString), .{});
}

/// Takes the whole of its `validate_bytes`.
fn hungry(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const block = try gpa.alloc(u8, 300);
    @memset(block, bytes[0]);
    gpa.free(block);
}

test "the elem bounds of a sorted map are in its size, a validator's block with them" {
    const Held = struct {
        m: zerde.SortedMap(cbor.Raw),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2, .elem = .{ .max_len = raw_item.len, .validate = hungry, .validate_bytes = 300 } } } };
    };
    try check(Held, .{});
}
