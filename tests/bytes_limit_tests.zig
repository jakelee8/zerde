//! The nesting limit of the writers that put a byte string out as a list, which is one container more.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;

const Hooked = struct {
    pub fn zerdeEncode(_: Hooked, encoder: anytype) anyerror!void {
        try encoder.writeBytes("a");
    }
};

/// Recursive types, so that a value nests as deeply as a test needs: each union and each of its `kids` is one container.
const Tree = union(enum) {
    bytes: zerde.ByteString,
    kids: []const Tree,
};

const HookTree = union(enum) {
    hook: Hooked,
    kids: []const HookTree,
};

/// `count` trees, each in the `kids` of the one before, around `leaf`: the last is the container number `2 * count - 1`, and
/// the value inside it opens the next.
fn chain(comptime T: type, arena: std.mem.Allocator, count: usize, leaf: T) !T {
    var tree = leaf;
    for (1..count) |_| {
        const kids = try arena.dupe(T, &.{tree});
        tree = .{ .kids = kids };
    }
    return tree;
}

const list = .{ .bytes = .list };

test "a list of bytes is one container more: at the nesting limit every writer refuses it" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    // The list of the last tree of 64 is the container 128, and of one more around them, 129.
    const fits = try chain(Tree, arena.allocator(), 64, .{ .bytes = .{ .bytes = "a" } });
    const deepest: []const Tree = &.{fits};
    try zerde.serializeWith(zerde.json, &out.writer, fits, list, .{});
    try zerde.serializeWith(zerde.json, &out.writer, deepest, .{ .bytes = .string }, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, deepest, list, .{}));

    var window: [1024]u8 = undefined;
    var resumed = zerde.resumable.Writer(zerde.json, []const Tree, list, .{}).init();
    try std.testing.expectError(error.JsonNestingTooDeep, while (true) {
        if ((resumed.fill(deepest, &window) catch |err| break @as(anyerror!void, err)).done) break {};
    });

    // The value writer, and the render of the stored bytes.
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{ .bytes = .list });
    defer writer.deinit();
    for (0..127) |_| try writer.beginArray();
    try writer.writeBytes("a");
    try writer.beginArray();
    try std.testing.expectError(error.JsonNestingTooDeep, writer.writeBytes("a"));

    var stored = try support.writeCbor(deepest, .{}, .{ .deterministic = true });
    defer stored.deinit();
    var render = zerde.resumable.Render(.{ .bytes = .list }).init();
    var rendered: [8192]u8 = undefined;
    try std.testing.expectError(error.JsonNestingTooDeep, render.fill(stored.written(), &rendered));
    var string_render = zerde.resumable.Render(.{ .bytes = .string }).init();
    try std.testing.expect((try string_render.fill(stored.written(), &rendered)).done);
}

test "an encoder's list counts for the nesting limit with the containers around its hook" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    const fits = try chain(HookTree, arena.allocator(), 64, .{ .hook = .{} });
    try zerde.serializeWith(zerde.json, &out.writer, fits, list, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, @as([]const HookTree, &.{fits}), list, .{}));
}
