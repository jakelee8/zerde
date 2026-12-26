//! The layout of `wire.Wire(T)` is the same on every target. Each assertion is comptime, so `build.zig` compiles this file for
//! 32-bit x86, which aligns a 64-bit integer to 4 bytes, and a run of the tests on another target sees a layout that differs
//! there.

const std = @import("std");
const assert = std.debug.assert;
const zerde = @import("zerde");
const wire = zerde.wire;

const Choice = union(enum) { small: u8, big: u64 };
const Wide = enum(u64) { a = 0, b = std.math.maxInt(u64) };
const Flags = packed struct(u64) { bits: u64 };

/// One member of each 64-bit form, each after a byte.
const Held = struct {
    a: u8,
    int: u64,
    b: u8,
    float: f64,
    c: u8,
    maybe: ?i64,
    d: u8,
    pair: [2]i64,
    e: u8,
    choice: Choice,
    f: u8,
    time: zerde.Timestamp,
    g: u8,
    wide: Wide,
    h: u8,
    flags: Flags,
    i: u8,
};

comptime {
    const node = wire.describe(Held, .{});
    // By hand: each 64-bit member starts at a multiple of 8, and the byte before it takes 8.
    const offsets = [_]usize{ 0, 8, 16, 24, 32, 40, 56, 64, 80, 88, 104, 112, 128, 136, 144, 152, 160 };
    for (node.members, offsets) |member, offset| assert(member.offset == offset);
    assert(node.size == 168 and node.alignment == 8);
    assert(node.members[5].node.value_offset == 8 and node.members[9].node.value_offset == 8);
    // An item of a list is not a member: it has the alignment that the target gives its type, at which it is resolved.
    for (.{ u64, i64, f64, [2]u64, Wide, Flags }) |T| assert(wire.describe([]const T, .{}).element.?.alignment == @alignOf(wire.Wire(T)));
    assert(@sizeOf(wire.Wire(zerde.Timestamp)) == 16 and @sizeOf(wire.Opt(u64)) == 16);
}
