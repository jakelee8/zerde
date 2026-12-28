//! The sizes of a wire read for a type that recurses through variants, sorted maps or another type, or holds one twice.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("wire_recursive_support.zig");
const allocator = std.testing.allocator;
const Choice = support.Choice;
const Mapped = support.Mapped;
const Ping = support.Ping;
const encoded = support.encoded;
const expectFits = support.expectFits;
const expectLargest = support.expectLargest;

test "a type that recurses through two variants has sizes that its largest values fit" {
    try expectLargest(Choice, 128, 100);
    try expectLargest(Choice, 6, 100);
}

test "a type that recurses through two sorted maps has sizes that its largest values fit" {
    try expectLargest(Mapped, 128, 100);
    try expectLargest(Mapped, 6, 100);
}

test "two types that recurse through each other have sizes that their largest values fit" {
    try expectLargest(Ping, 128, 100);
    try expectLargest(Ping, 6, 100);
}

/// A type that holds two lists of the one below it, `levels` down to a `u32`: it has two paths to the power of `levels`.
fn Forked(comptime levels: usize) type {
    if (levels == 0) return u32;
    const Below = Forked(levels - 1);
    return struct {
        x: []const Below,
        y: []const Below,
        pub const serde = .{ .deny_unknown_fields = true };
    };
}

test "a type that holds another twice at each of many levels has sizes and resumable reads and writes" {
    const Top = Forked(24);
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const input = try encoded(state.allocator(), Top{ .x = &.{}, .y = &.{} });
    try expectFits(Top, cfg.limits, input);

    var window: [256]u8 = undefined;
    var write = zerde.resumable.Writer(zerde.cbor, Top, .{}, .{ .deterministic = true }).init();
    const filled = try write.fill(.{ .x = &.{}, .y = &.{} }, &window);
    try std.testing.expectEqualSlices(u8, input, window[0..filled.len]);
}
