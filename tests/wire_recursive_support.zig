//! Types that recurse through more than one member, the largest values they have within the limits, and the reads that take
//! them into buffers of exactly the stated sizes.

const std = @import("std");
const zerde = @import("zerde");
const wire = zerde.wire;
const allocator = std.testing.allocator;

pub const Two = struct {
    l: []const Two,
    r: []const Two,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const Three = struct {
    a: []const Three,
    b: []const Three,
    c: []const Three,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const Optional = struct {
    l: ?[]const Optional,
    r: ?[]const Optional,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const Choice = union(enum) {
    l: []const Choice,
    r: []const Choice,
};

pub const Mapped = struct {
    l: zerde.SortedMap(Mapped),
    r: zerde.SortedMap(Mapped),
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const Ping = struct {
    a: []const Pong,
    b: []const Pong,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const Pong = struct {
    c: []const Ping,
    d: []const Ping,
    pub const serde = .{ .deny_unknown_fields = true };
};

/// The type of the values that a node of type `T` holds, in each of its members.
fn Kid(comptime T: type) type {
    const Member = switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_types[0],
        .@"union" => |info| info.field_types[0],
        else => unreachable,
    };
    return switch (@typeInfo(Member)) {
        .optional => |info| @typeInfo(info.child).pointer.child,
        .pointer => |info| info.child,
        else => Member.Value,
    };
}

/// A node of type `T` that holds `kids`, dealt to its members in turn from the member `first`.
fn node(comptime T: type, arena: std.mem.Allocator, first: usize, kids: []const Kid(T)) !T {
    const names = switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_names,
        .@"union" => |info| info.field_names,
        else => unreachable,
    };
    var parts: [names.len]std.ArrayList(Kid(T)) = @splat(.empty);
    for (kids, first..) |kid, at| try parts[at % names.len].append(arena, kid);
    if (@typeInfo(T) == .@"union") {
        inline for (names, 0..) |name, index| {
            if (index == first % names.len) return @unionInit(T, name, kids);
        }
        unreachable;
    }
    var out: T = undefined;
    inline for (names, 0..) |name, index| {
        const Member = @FieldType(T, name);
        const items = parts[index].items;
        if (comptime @typeInfo(Member) == .@"struct") {
            const entries = try arena.alloc(Member.Entry, items.len);
            for (entries, items, 0..) |*entry, item, at| entry.* = .{ .key = try std.fmt.allocPrint(arena, "k{d:0>5}", .{at}), .value = item };
            @field(out, name) = .{ .entries = entries };
        } else {
            @field(out, name) = items;
        }
    }
    return out;
}

/// `count` nodes that hold nothing.
fn leaves(comptime T: type, arena: std.mem.Allocator, count: usize) ![]T {
    const out = try arena.alloc(T, count);
    for (out) |*leaf| leaf.* = try node(T, arena, 0, &.{});
    return out;
}

/// A chain of `levels` nodes, each in the next member of the one above it, where every node of the chain but the last holds
/// `beside` leaves more. The top holds `extra` leaves besides.
fn chain(comptime T: type, arena: std.mem.Allocator, levels: usize, at: usize, beside: usize, extra: usize) anyerror!T {
    if (levels == 1) return node(T, arena, at, try leaves(Kid(T), arena, extra));
    const kids = try leaves(Kid(T), arena, 1 + beside + extra);
    kids[0] = try chain(Kid(T), arena, levels - 1, at + 1, beside, 0);
    return node(T, arena, at, kids);
}

/// The items of the whole input of a value of `nodes` nodes: the node, and a key and a container for each member of a struct,
/// or for the one variant of a union, and a key besides for each node that is the value of a map.
fn itemsOf(comptime T: type, nodes: usize) usize {
    return switch (@typeInfo(T)) {
        .@"union" => 3 * nodes,
        else => if (T == Mapped) 6 * nodes - 1 else (1 + 2 * @typeInfo(T).@"struct".field_names.len) * nodes,
    };
}

/// The deterministic CBOR of `value`.
pub fn encoded(arena: std.mem.Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    return out.written();
}

/// Every read of `input` gets buffers of exactly the sizes of `T` under `limits`, and so does the write of what it read.
pub fn expectFits(comptime T: type, comptime limits: zerde.Limits, input: []const u8) !void {
    const lenient = .{ .limits = limits };
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };
    inline for (.{ strict, lenient }) |cfg| {
        const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, T, .{}, cfg);
        const region = try allocator.alignedAlloc(u8, .@"16", input.len + sizes.total());
        defer allocator.free(region);
        @memcpy(region[0..input.len], input);
        const output = region[input.len..][0..sizes.output];
        const base = @intFromPtr(region.ptr);
        const decoded = try wire.decode(zerde.cbor, T, output, region[input.len + sizes.output ..], base, region[0..input.len], .{}, cfg);

        const arena_bytes = try allocator.alignedAlloc(u8, .@"16", comptime wire.encodeArenaSize(zerde.cbor, T, .{}, cfg));
        defer allocator.free(arena_bytes);
        var arena = std.heap.FixedBufferAllocator.init(arena_bytes);
        var written: std.Io.Writer.Allocating = .init(allocator);
        defer written.deinit();
        const regions = [_][]const u8{region};
        try wire.encode(zerde.cbor, T, &arena, .{ .base = base, .regions = &regions }, decoded.value, &written.writer, .{}, .{ .deterministic = true }, cfg);
        try std.testing.expectEqualSlices(u8, input, written.written());
    }
    inline for (.{ wire.SizeMode.resumable, wire.SizeMode.stream }) |mode| {
        const sizes = comptime wire.sizes(mode, T, .{}, strict);
        const output = try allocator.alignedAlloc(u8, .@"16", sizes.output);
        defer allocator.free(output);
        const Read = if (mode == .stream) wire.StreamResumable(T, .{}, strict) else wire.Resumable(T, .{}, strict);
        var read = Read.init(output, @intFromPtr(output.ptr));
        try std.testing.expect(try read.feed(input));
        _ = try read.finish();
    }
}

/// The values of `T` that take the most of the output within `nodes` nodes and `depth` containers: one list of all of them, a
/// chain as deep as `depth` allows with the rest at the top, and such a chain with a list at each level. One node more is over
/// `max_items`, and one level more is over `max_depth`.
pub fn expectLargest(comptime T: type, comptime depth: usize, comptime nodes: usize) !void {
    const limits: zerde.Limits = .{ .max_depth = depth, .max_items = comptime itemsOf(T, nodes), .max_string_len = 8 };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    // A node and the list, or the map, that holds the next one are two containers.
    const levels: usize = @min(depth / 2, nodes);
    const beside = (nodes - levels) / (levels - 1);
    const values = [_]T{
        try node(T, arena, 0, try leaves(Kid(T), arena, nodes - 1)),
        try chain(T, arena, levels, 0, 0, nodes - levels),
        try chain(T, arena, levels, 0, beside, (nodes - levels) - beside * (levels - 1)),
    };
    for (values) |value| {
        const input = try encoded(arena, value);
        try expectFits(T, limits, input);
    }
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };
    const over = try encoded(arena, try node(T, arena, 0, try leaves(Kid(T), arena, nodes)));
    try expectRefused(T, error.TooManyItems, over, strict);
    // A write refuses more than 128 containers itself, so the default has no value past it to read.
    if (depth < 128) {
        const deeper = try encoded(arena, try chain(T, arena, levels + 1, 0, 0, 0));
        try expectRefused(T, error.CborNestingTooDeep, deeper, strict);
    }
}

fn expectRefused(comptime T: type, expected: anyerror, input: []const u8, comptime cfg: anytype) !void {
    var region: [1 << 17]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    try std.testing.expectError(expected, wire.decode(zerde.cbor, T, region[std.mem.alignForward(usize, input.len, 16)..], &.{}, @intFromPtr(&region), region[0..input.len], .{}, cfg));
}
