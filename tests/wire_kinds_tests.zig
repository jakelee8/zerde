//! The read is the judge of a wire size: each kind that holds values, inside each, filled as far as the config allows and as
//! deep as it allows, is read by each of the wire reads into regions of exactly the sizes stated for it.

const std = @import("std");
const zerde = @import("zerde");
const wire = zerde.wire;
const cbor = zerde.cbor;
const allocator = std.testing.allocator;

/// The length of every text, key and `Raw`, which is the config's `max_string_len`.
const text_len = 64;

const Holds = enum { list, array, optional, map, struct_, by_position, tagged, untagged };

fn Of(comptime kind: Holds, comptime T: type) type {
    return switch (kind) {
        .list => []const T,
        .array => [2]T,
        .optional => ?T,
        .map => zerde.SortedMap(T),
        .struct_ => struct {
            a: T,
            b: T,
            pub const serde = .{ .deny_unknown_fields = true };
        },
        .by_position => struct {
            a: T,
            b: T,
            pub const serde = .{ .deny_unknown_fields = true, .struct_repr = .array };
        },
        .tagged => union(enum) { some: T, none },
        .untagged => union(enum) {
            some: T,
            none,
            pub const serde = .{ .union_repr = .untagged };
        },
    };
}

fn takesNull(comptime kind: Holds) bool {
    return kind == .optional or kind == .untagged;
}

/// A map of twenty small keys and values: more keys than its bytes suggest.
const raw_item = blk: {
    var bytes: [1 + 2 * 20]u8 = undefined;
    bytes[0] = 0xb4;
    for (0..20) |i| {
        bytes[1 + 2 * i] = i;
        bytes[2 + 2 * i] = 1;
    }
    const final = bytes;
    break :blk final;
};

const text: [text_len]u8 = @splat('t');

/// Two entries of every list and sorted map, and everything present.
fn full(comptime T: type) T {
    if (T == []const u8) return &text;
    if (T == cbor.Raw) return .{ .bytes = &raw_item };
    if (T == zerde.ByteString) return .{ .bytes = &text };
    return switch (@typeInfo(T)) {
        .optional => |info| full(info.child),
        .array => |info| @splat(full(info.child)),
        .pointer => |info| blk: {
            const two: [2]info.child = @splat(full(info.child));
            const final = two;
            break :blk &final;
        },
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "Value")) {
                const entries = [2]T.Entry{
                    .{ .key = text[1..] ++ "0", .value = full(T.Value) },
                    .{ .key = text[1..] ++ "1", .value = full(T.Value) },
                };
                const final = entries;
                break :blk .{ .entries = &final };
            }
            var out: T = undefined;
            for (info.field_names, info.field_types) |name, FieldType| @field(out, name) = full(FieldType);
            break :blk out;
        },
        .@"union" => |info| @unionInit(T, info.field_names[0], full(info.field_types[0])),
        else => unreachable,
    };
}

/// The items of the deterministic CBOR of `full(T)`: every value and every key.
fn items(comptime T: type) comptime_int {
    @setEvalBranchQuota(100_000);
    if (T == []const u8 or T == zerde.ByteString) return 1;
    if (T == cbor.Raw) return 1 + 2 * 20;
    return switch (@typeInfo(T)) {
        .optional => |info| items(info.child),
        .array => |info| 1 + info.len * items(info.child),
        .pointer => |info| 1 + 2 * items(info.child),
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "Value")) break :blk 1 + 2 * (1 + items(T.Value));
            var sum: usize = 1;
            inline for (info.field_types) |FieldType| sum += items(FieldType) + @as(comptime_int, if (comptime (zerde.reflect.structRepr(T) == .map)) 1 else 0);
            break :blk sum;
        },
        .@"union" => |info| items(info.field_types[0]) + if (comptime (zerde.reflect.unionRepr(T) == .untagged)) 0 else 2,
        else => unreachable,
    };
}

/// The containers open at the deepest place of `full(T)`.
fn depth(comptime T: type) comptime_int {
    if (T == []const u8 or T == zerde.ByteString) return 0;
    if (T == cbor.Raw) return 1;
    return switch (@typeInfo(T)) {
        .optional => |info| depth(info.child),
        .array => |info| 1 + depth(info.child),
        .pointer => |info| 1 + depth(info.child),
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "Value")) break :blk 1 + depth(T.Value);
            var most: usize = 0;
            inline for (info.field_types) |FieldType| most = @max(most, depth(FieldType));
            break :blk 1 + most;
        },
        .@"union" => |info| depth(info.field_types[0]) + if (comptime (zerde.reflect.unionRepr(T) == .untagged)) 0 else 1,
        else => unreachable,
    };
}

/// Reads `full(T)` by each wire read, under the tightest limits that take it, into regions of exactly the stated sizes.
fn check(comptime T: type, comptime serde_cfg: anytype) !void {
    @setEvalBranchQuota(100_000);
    const value = comptime full(T);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(cbor, &out.writer, value, serde_cfg, .{ .deterministic = true });
    const input = out.written();

    const limits = .{ .max_string_len = text_len, .max_items = items(T), .max_depth = depth(T) };
    const lenient = .{ .max_string_len = limits.max_string_len, .max_items = limits.max_items, .max_depth = limits.max_depth, .max_input_bytes = 4096 };
    const strict = .{ .mode = cbor.Mode.strict, .max_string_len = limits.max_string_len, .max_items = limits.max_items, .max_depth = limits.max_depth };
    // The limits are the value's own: one less of any refuses it.
    try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(cbor, T, allocator, input, serde_cfg, .{ .max_items = limits.max_items - 1 }));
    try std.testing.expectError(error.CborNestingTooDeep, zerde.parseSliceWith(cbor, T, allocator, input, serde_cfg, .{ .max_depth = limits.max_depth - 1 }));

    inline for (.{ lenient, strict }) |read| {
        const sizes = comptime wire.regionSizes(cbor, T, serde_cfg, read);
        const region = try allocator.alignedAlloc(u8, .@"16", 4096 + sizes.output);
        defer allocator.free(region);
        const scratch = try allocator.alloc(u8, sizes.scratch);
        defer allocator.free(scratch);
        @memcpy(region[0..input.len], input);
        _ = try wire.decodeInto(cbor, T, region[4096..], scratch, @intFromPtr(region.ptr), region[0..input.len], serde_cfg, read);
    }
    inline for (.{ wire.Resumable, wire.StreamResumable }, .{ wire.resumableRegionSizes, wire.streamRegionSizes }) |Read, sizesOf| {
        const sizes = comptime sizesOf(T, serde_cfg, strict);
        try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
        const output = try allocator.alignedAlloc(u8, .@"16", sizes.output);
        defer allocator.free(output);
        var decoder: Read(T, serde_cfg, strict) = undefined;
        decoder.init(output, @intFromPtr(output.ptr));
        try std.testing.expect(try decoder.feed(input));
        _ = try decoder.finish();
    }
}

fn checkHolder(comptime outer: Holds) !void {
    inline for (@typeInfo(Holds).@"enum".field_names) |name| {
        const inner = @field(Holds, name);
        // An optional has no optional in it, and neither it nor an untagged union takes null twice.
        if (comptime !(takesNull(outer) and takesNull(inner))) try check(Of(outer, Of(inner, []const u8)), .{});
    }
}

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

test "every kind in a struct" {
    try checkHolder(.struct_);
}

test "every kind in a struct by position" {
    try checkHolder(.by_position);
}

test "every kind in a tagged union" {
    try checkHolder(.tagged);
}

test "every kind in an untagged union" {
    try checkHolder(.untagged);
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
