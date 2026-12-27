//! The size that a wire read needs for a type that recurses through more than one member, and the largest values such a type
//! has within the limits.

const std = @import("std");
const zerde = @import("zerde");
const wire = zerde.wire;
const allocator = std.testing.allocator;

const Two = struct {
    l: []const Two,
    r: []const Two,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Three = struct {
    a: []const Three,
    b: []const Three,
    c: []const Three,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Optional = struct {
    l: ?[]const Optional,
    r: ?[]const Optional,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Choice = union(enum) {
    l: []const Choice,
    r: []const Choice,
};

const Mapped = struct {
    l: zerde.SortedMap(Mapped),
    r: zerde.SortedMap(Mapped),
    pub const serde = .{ .deny_unknown_fields = true };
};

const Ping = struct {
    a: []const Pong,
    b: []const Pong,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Pong = struct {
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
fn encoded(arena: std.mem.Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    return out.written();
}

/// Every read of `input` gets buffers of exactly the sizes of `T` under `limits`, and so does the write of what it read.
fn expectFits(comptime T: type, comptime limits: anytype, input: []const u8) !void {
    const lenient = .{ .limits = limits };
    const strict = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };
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
fn expectLargest(comptime T: type, comptime depth: usize, comptime nodes: usize) !void {
    const limits = .{ .max_depth = depth, .max_items = comptime itemsOf(T, nodes), .max_string_len = 8 };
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
    const strict = .{ .mode = zerde.cbor.Mode.strict, .limits = limits };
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

test "a type that recurses through two members has sizes that its largest values fit" {
    try expectLargest(Two, 128, 100);
    try expectLargest(Two, 6, 100);
}

test "a type that recurses through three members has sizes that its largest values fit" {
    try expectLargest(Three, 128, 100);
    try expectLargest(Three, 6, 100);
}

test "a type that recurses through two optional lists has sizes that its largest values fit" {
    try expectLargest(Optional, 128, 100);
    try expectLargest(Optional, 6, 100);
}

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

test "a recursive type whose lists have a max_len of their own has sizes, though their product is past any integer" {
    const Capped = struct {
        l: []const @This(),
        r: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .l = .{ .max_len = 4 }, .r = .{ .max_len = 4 } } };
    };
    const limits = .{ .max_items = 500 };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    // A complete tree of two children in each list: 1 + 4 + 16 + 64 nodes, and one level of one child more below some.
    const full = struct {
        fn of(a: std.mem.Allocator, left: *usize, levels: usize) anyerror!Capped {
            var lists: [2]std.ArrayList(Capped) = .{ .empty, .empty };
            if (levels != 0) for (0..8) |at| {
                if (left.* == 0) break;
                left.* -= 1;
                try lists[at / 4].append(a, try of(a, left, levels - 1));
            };
            return .{ .l = lists[0].items, .r = lists[1].items };
        }
    };
    var left: usize = 99;
    const input = try encoded(arena, try full.of(arena, &left, 3));
    try expectFits(Capped, limits, input);
}

test "a struct with a check below a recursion is rebuilt within the depth that is left where it is nearest to the root" {
    const Row = struct {
        flags: []const bool,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .flags = .{ .max_len = 4 } } };
    };
    const Checked = struct {
        rows: []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 3 } } };
        pub fn check(_: @This()) !void {}
    };
    const Top = struct {
        c: Checked,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 3 } };
    // The read: three wire rows of 8 bytes. The check: three typed rows, whose flags are below `max_depth`.
    try std.testing.expectEqual(@as(usize, (3 * 8 + 3) + (3 * @sizeOf(Row) + @alignOf(Row) - 1) + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Top, .{}, cfg)).output);
}

test "an optional of an untagged union costs what the union's payload costs" {
    const Either = union(enum) {
        count: u32,
        all: []const u32,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Held = struct {
        e: ?Either,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .e = .{ .max_len = 5 } } };
    };
    const Items = struct {
        e: []const ?Either,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .e = .{ .max_len = 2, .elem = .{ .max_len = 5 } } } };
    };
    // A field's bounds do not reach a variant's payload, which has its own: none here, so the budget states it.
    const budget = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } };
    try std.testing.expectEqual(@as(usize, (4 + 4) * 10 + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Held, .{}, budget)).output);
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf(wire.Wire(?Either)) + @alignOf(wire.Wire(?Either)) - 1 + (4 + 4) * 10 + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Items, .{}, budget)).output);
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
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const input = try encoded(state.allocator(), Top{ .x = &.{}, .y = &.{} });
    try expectFits(Top, cfg.limits, input);

    var window: [256]u8 = undefined;
    var write = zerde.resumable.Writer(zerde.cbor, Top, .{}, .{ .deterministic = true }).init();
    const filled = try write.fill(.{ .x = &.{}, .y = &.{} }, &window);
    try std.testing.expectEqualSlices(u8, input, window[0..filled.len]);
}

test "a recursive type is charged one time for each level of max_depth and no further" {
    const Capped = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
    };
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 4 } };
    // The lists at depth 1 (one) and at depth 3 (two) each hold two spans of 8 bytes. A list at depth 5 is past `max_depth`.
    try std.testing.expectEqual(@as(usize, 3 * (2 * 8 + 3) + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Capped, .{}, cfg)).output);
}
