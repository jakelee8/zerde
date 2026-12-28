//! The sizes of wire reads of large schemas, and figures of recursive and nested types, worked out by hand.

const std = @import("std");
const zerde = @import("zerde");
const wire = zerde.wire;

/// The type number `at` of a tree of `count` structs, each with a check, that holds the three below it, and a `u32` past them.
fn Wide(comptime count: usize, comptime at: usize) type {
    if (at >= count) return u32;
    return struct {
        s: []const u8,
        a: []const Wide(count, 3 * at + 1),
        b: []const Wide(count, 3 * at + 2),
        c: []const Wide(count, 3 * at + 3),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = at + 1 }, .a = .{ .max_len = 1 }, .b = .{ .max_len = 1 }, .c = .{ .max_len = 1 } } };
        pub fn check(_: @This()) !void {}
    };
}

/// `Wide` without the check.
fn Plain(comptime count: usize, comptime at: usize) type {
    if (at >= count) return u32;
    return struct {
        s: []const u8,
        a: []const Plain(count, 3 * at + 1),
        b: []const Plain(count, 3 * at + 2),
        c: []const Plain(count, 3 * at + 3),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = at + 1 }, .a = .{ .max_len = 1 }, .b = .{ .max_len = 1 }, .c = .{ .max_len = 1 } } };
    };
}

/// The type number `at` of a cycle of `count` structs, each with a check.
fn Ring(comptime count: usize, comptime at: usize) type {
    return struct {
        next: []const Ring(count, (at + 1) % count),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .next = .{ .max_len = 1 } } };
        pub fn check(_: @This()) !void {}
    };
}

test "a schema of 200 structs has sizes, with a check in each and with none" {
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    inline for (.{ Wide(200, 0), Plain(200, 0) }) |T| {
        try std.testing.expect((comptime wire.sizes(.{ .whole = zerde.cbor }, T, .{}, cfg)).output > 256);
        try std.testing.expect((comptime wire.sizes(.resumable, T, .{}, cfg)).output > 256);
        _ = @sizeOf(wire.Resumable(T, .{}, cfg));
    }
}

test "a cycle of 100 structs, each with a check, has sizes down to max_depth" {
    const T = Ring(100, 0);
    // A list at every other level of the 128: 64 of one item, each read as a span of 8 bytes and rebuilt as a slice.
    const read = 64 * (8 + 3);
    const check = 64 * (@sizeOf(T) + @alignOf(T) - 1);
    try std.testing.expectEqual(@as(usize, read + check + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, T, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict })).output);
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
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 3 } };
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
    const budget: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } };
    try std.testing.expectEqual(@as(usize, (4 + 4) * 10 + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Held, .{}, budget)).output);
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf(wire.Wire(?Either)) + @alignOf(wire.Wire(?Either)) - 1 + (4 + 4) * 10 + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Items, .{}, budget)).output);
}

test "a recursive type is charged one time for each level of max_depth and no further" {
    const Capped = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
    };
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 4 } };
    // The lists at depth 1 (one) and at depth 3 (two) each hold two spans of 8 bytes. A list at depth 5 is past `max_depth`.
    try std.testing.expectEqual(@as(usize, 3 * (2 * 8 + 3) + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, Capped, .{}, cfg)).output);
}

test "a recursive type with a check and two lists has sizes" {
    const Checked = struct {
        l: []const @This(),
        r: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true };
        pub fn check(_: @This()) !void {}
    };
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } };
    try std.testing.expect((comptime wire.sizes(.{ .whole = zerde.cbor }, Checked, .{}, cfg)).output > 256);
}
