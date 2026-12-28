//! A size is no more than what the items and the input allow, whatever the bounds of the fields multiply to: a type that recurses
//! through a list with a `max_len` multiplies it past any integer. The largest values are read in buffers of exactly the size.

const std = @import("std");
const zerde = @import("zerde");
const wire = zerde.wire;
const allocator = std.testing.allocator;

/// A node with a declared default that is copied into the output, and a string.
const Node = struct {
    name: []const u8,
    ids: []const u32 = &.{ 1, 2, 3 },
    kids: []const Node,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 }, .ids = .{ .max_len = 3 }, .kids = .{ .max_len = 4 } } };
};

/// `Node` as an input that leaves the default out states it.
const Bare = struct {
    name: []const u8,
    kids: []const Bare,
};

/// A node with a literal and a default that a rebuild allocates, checked at every node.
const Tagged = struct {
    id: *const [3:0]u8,
    flags: []const bool = &.{true},
    kids: []const Tagged,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .flags = .{ .max_len = 2 }, .kids = .{ .max_len = 4 } } };
    pub fn check(_: Tagged) !void {}
};

const Untagged = struct {
    id: *const [3:0]u8,
    kids: []const Untagged,
};

/// The items of a node that leaves its default out: the map, and a key and a value for each of its two members.
const node_items = 5;
/// The nodes of a tree of four children each: the root, 4, 16 and 20.
const nodes = 41;

/// The values of a `T` in levels, four below each, up to `count` of them: `fill` sets what is not the list of children.
fn tree(comptime T: type, arena: std.mem.Allocator, count: usize, leaf: T) !T {
    const all = try arena.alloc(T, count);
    var at = count;
    while (at > 0) {
        at -= 1;
        all[at] = leaf;
        const first = 4 * at + 1;
        if (first < count) all[at].kids = all[first..@min(first + 4, count)];
    }
    return all[0];
}

fn encoded(comptime Format: type, arena: std.mem.Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
    try zerde.serializeWith(Format, &out.writer, value, .{}, cfg);
    return out.written();
}

fn expectWhole(comptime Format: type, comptime T: type, comptime cfg: anytype, input: []const u8) !void {
    const sizes = comptime wire.sizes(.{ .whole = Format }, T, .{}, cfg);
    const region = try allocator.alignedAlloc(u8, .@"16", input.len + sizes.total());
    defer allocator.free(region);
    @memcpy(region[0..input.len], input);
    const output = region[input.len..][0..sizes.output];
    _ = try wire.decode(Format, T, output, region[input.len + sizes.output ..], @intFromPtr(region.ptr), region[0..input.len], .{}, cfg);
}

fn expectChunked(comptime mode: wire.SizeMode, comptime T: type, comptime cfg: anytype, input: []const u8) !void {
    const sizes = comptime wire.sizes(mode, T, .{}, cfg);
    const output = try allocator.alignedAlloc(u8, .@"16", sizes.output);
    defer allocator.free(output);
    const Read = if (mode == .stream) wire.StreamResumable(T, .{}, cfg) else wire.Resumable(T, .{}, cfg);
    var read = Read.init(output, @intFromPtr(output.ptr));
    try std.testing.expect(try read.feed(input));
    _ = try read.finish();
}

/// `value` in its wire layout is written through an arena of exactly `bound` bytes, to what a write of `value` gives.
fn expectWritten(comptime T: type, value: T, comptime bound: usize, comptime read_cfg: anytype) !void {
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    const region = try allocator.alignedAlloc(u8, .@"16", 64 * 1024);
    defer allocator.free(region);
    var held = std.heap.FixedBufferAllocator.init(region);
    const regions = [_][]const u8{region};
    const memory: wire.Memory = .{ .base = @intFromPtr(region.ptr), .regions = &regions };
    var made: wire.Wire(T) = undefined;
    try wire.toWire(T, held.allocator(), memory, value, &made);

    const bytes = try allocator.alignedAlloc(u8, .@"16", bound);
    defer allocator.free(bytes);
    var rebuild = std.heap.FixedBufferAllocator.init(bytes);
    var written: std.Io.Writer.Allocating = .init(allocator);
    defer written.deinit();
    try wire.encode(zerde.cbor, T, &rebuild, memory, made, &written.writer, .{}, .{ .deterministic = true }, read_cfg);
    try std.testing.expectEqualSlices(u8, try encoded(zerde.cbor, arena, value), written.written());
}

test "the defaults and the texts of a recursive type are charged for no more structs and strings than there are items" {
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    const limits: zerde.Limits = .{ .max_items = node_items * nodes };
    const lenient = .{ .limits = limits };
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };

    // A wire node is three spans.
    const lists = (24 + 4) * limits.max_items;
    const defaults = (3 * 4 + 3) * limits.max_items;
    const texts = 8 * limits.max_items;
    try std.testing.expectEqual(@as(usize, lists + defaults + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Node, .{}, strict)).output);
    try std.testing.expectEqual(@as(usize, lists + texts + defaults + 256), (comptime wire.sizes(.resumable, Node, .{}, strict)).output);
    try std.testing.expectEqual(@as(usize, lists + defaults + 256), (comptime wire.sizes(.stream, Node, .{}, strict)).output);
    // All the texts together come from the input.
    const short: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = node_items * nodes, .max_input_bytes = 1000 } };
    try std.testing.expectEqual(@as(usize, lists + 1000 + defaults + 256), (comptime wire.sizes(.resumable, Node, .{}, short)).output);

    const bare = try tree(Bare, arena, nodes, .{ .name = "\n\n\n\n\n\n\n\n", .kids = &.{} });
    const cbor = try encoded(zerde.cbor, arena, bare);
    try expectWhole(zerde.cbor, Node, strict, cbor);
    try expectWhole(zerde.cbor, Node, lenient, cbor);
    // Every string is escaped, so each is written into the output.
    try expectWhole(zerde.json, Node, lenient, try encoded(zerde.json, arena, bare));
    try expectChunked(.resumable, Node, strict, cbor);
    try expectChunked(.stream, Node, strict, cbor);
}

test "a resumable read holds its input to the default max_input_bytes, and so do the texts it copies" {
    const Texts = struct {
        all: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .all = .{ .max_len = 20, .elem = .{ .max_len = 1 << 20 } } } };
    };
    // A literal: a `ReadConfig` names every limit, and this read names none.
    const strict = .{ .mode = zerde.cbor.Mode.strict };
    const held = 16 * 1024 * 1024;
    try std.testing.expectEqual(@as(usize, (20 * 8 + 3) + held + 256), (comptime wire.sizes(.resumable, Texts, .{}, strict)).output);
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    const long = try arena.alloc(u8, 1 << 20);
    @memset(long, 'a');
    // Sixteen strings of 1 MiB, the last as much shorter as the heads take of the input.
    var all: [16][]const u8 = @splat(long);
    all[15] = long[0 .. long.len - 128];
    try expectChunked(.resumable, Texts, strict, try encoded(zerde.cbor, arena, .{ .all = @as([]const []const u8, &all) }));
}

test "the rebuild of a check in a recursive type is charged by the items, its literals and defaults too" {
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    const limits: zerde.Limits = .{ .max_items = node_items * nodes };
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };

    // The read: three spans for each node, and one byte for the default. The check: the typed node, its default, and its literal,
    // of which the root holds one more.
    const read = (24 + 4) * limits.max_items + limits.max_items;
    const check = (@sizeOf(Tagged) + @alignOf(Tagged)) * limits.max_items + limits.max_items + 4 * (limits.max_items + 1);
    try std.testing.expectEqual(@as(usize, read + check + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Tagged, .{}, strict)).output);

    const input = try encoded(zerde.cbor, arena, try tree(Untagged, arena, nodes, .{ .id = "abc", .kids = &.{} }));
    try expectWhole(zerde.cbor, Tagged, strict, input);
    try expectWhole(zerde.cbor, Tagged, .{ .limits = limits }, input);
    try expectChunked(.resumable, Tagged, strict, input);
}

test "the arena of a write of a recursive type is charged by the items it rebuilds, and the root holds a literal besides" {
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    const read_cfg = .{ .limits = .{ .max_items = 100 } };
    const bound = comptime wire.encodeArenaSize(zerde.cbor, Tagged, .{}, read_cfg);
    try std.testing.expectEqual(@as(usize, (@sizeOf(Tagged) + @alignOf(Tagged)) * 100 + 4 * 101), bound);

    // `encode` counts the items of the lists it rebuilds: 100 of them below the root.
    const value = try tree(Tagged, arena, 101, .{ .id = "abc", .flags = &.{}, .kids = &.{} });
    try expectWritten(Tagged, value, bound, read_cfg);
}

test "the literals that a node holds by value are those of its fields, of each item of an array and of its largest variant" {
    const Named = struct {
        a: *const [3:0]u8,
        b: [2]*const [1:0]u8,
        c: union(enum) { short: *const [1:0]u8, long: *const [9:0]u8 },
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 4 } } };
    };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const read_cfg = .{ .limits = .{ .max_items = 100 } };
    const bound = comptime wire.encodeArenaSize(zerde.cbor, Named, .{}, read_cfg);
    // With their zero bytes: 4, twice 2, and the 10 of the longer variant.
    try std.testing.expectEqual(@as(usize, (@sizeOf(Named) + @alignOf(Named)) * 100 + (4 + 2 * 2 + 10) * 101), bound);
    const leaf: Named = .{ .a = "abc", .b = .{ "x", "y" }, .c = .{ .long = "123456789" }, .kids = &.{} };
    try expectWritten(Named, try tree(Named, state.allocator(), 101, leaf), bound, read_cfg);
}
