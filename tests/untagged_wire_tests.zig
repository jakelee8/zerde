//! Untagged unions in a resumable read and write and in the wire layout.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("untagged_support.zig");
const common = @import("support.zig");
const allocator = std.testing.allocator;
const Num2 = support.Num2;
const IntOnly = support.IntOnly;
const U8OrFloat = support.U8OrFloat;
const Scalar = support.Scalar;
const Member = support.Member;
const Item = support.Item;
const Items = support.Items;
const Json = support.Json;
const TextOrBlob = support.TextOrBlob;
const Mode = support.Mode;
const cborBytes = support.cborBytes;
const det = support.det;
const strict = support.strict;
const readJson = support.readJson;
const readCbor = support.readCbor;

const wire = zerde.wire;

// ---- the resumable read and write ----------------------------------------------------------------------------

const chunk_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 4096 } };

const Point = struct {
    label: []const u8,
    x: u32,
    pub const serde = .{ .deny_unknown_fields = true };
};

/// A struct payload is built in the union itself, so a read that came back to it with a fresh destination would lose a field.
const PointOrNumber = union(enum) {
    point: Point,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

fn deterministicBytes(comptime T: type, value: T) ![]u8 {
    var out = try cborBytes(value, det);
    return out.toOwnedSlice();
}

fn readInChunks(comptime T: type, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) !T {
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    var start: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[start..cut]);
        start = cut;
    }
    _ = try decoder.feed(input[start..]);
    return decoder.finish();
}

/// The strict CBOR of `value`, fed cut at every offset and byte by byte, reads as `value` does from the whole input.
fn expectChunked(comptime T: type, value: T) !void {
    const input = try deterministicBytes(T, value);
    defer allocator.free(input);
    const whole = try readCbor(T, chunk_read, input);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(value, whole);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        const got = try readInChunks(T, arena, input, &.{cut});
        try std.testing.expectEqualDeep(whole, got);
    }
    _ = arena_state.reset(.retain_capacity);
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expectEqualDeep(whole, try decoder.finish());
}

test "a resumable read of an untagged union is the whole read, cut anywhere" {
    const scalars = [_]Scalar{ .none, .{ .boolean = false }, .{ .integer = -1000 }, .{ .float = 1.5 }, .{ .text = "a longer text than a head" } };
    for (scalars) |scalar| try expectChunked(Scalar, scalar);
    try expectChunked(Num2, .{ .float = 2.0 });
    try expectChunked(Num2, .{ .integer = 2 });
    try expectChunked(PointOrNumber, .{ .point = .{ .label = "somewhere", .x = 300 } });
    try expectChunked(PointOrNumber, .{ .number = 5 });
    const list: Item = .{ .list = &.{ .{ .integer = 1 }, .{ .text = "abc" }, .none, .{ .float = 0.5 } } };
    try expectChunked(Item, list);
    const member_entries = [_]zerde.SortedMap(Member).Entry{
        .{ .key = "a", .value = .{ .scalar = .{ .float = 1.5 } } },
        .{ .key = "bb", .value = .{ .list = &.{ .{ .boolean = true }, .{ .integer = 2 } } } },
    };
    const entries = [_]Items.Entry{
        .{ .key = "n", .value = .{ .scalar = .{ .integer = 3 } } },
        .{ .key = "dims", .value = .{ .object = .{ .entries = &member_entries } } },
        .{ .key = "tags", .value = list },
    };
    try expectChunked(Items, .{ .entries = &entries });
}

/// `input` (strict CBOR) reads as `expected` when fed whole, cut at every offset and byte by byte.
fn expectChunkedInput(comptime T: type, input: []const u8, expected: T) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        try std.testing.expectEqualDeep(expected, try readInChunks(T, arena, input, &.{cut}));
    }
    _ = arena_state.reset(.retain_capacity);
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expectEqualDeep(expected, try decoder.finish());
}

test "a resumable read picks a number's variant by its head and its size, cut anywhere" {
    try expectChunkedInput(Num2, &.{0x02}, .{ .integer = 2 });
    try expectChunkedInput(Num2, &.{ 0xf9, 0x40, 0x00 }, .{ .float = 2.0 });
    try expectChunkedInput(Num2, &.{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = 18446744073709551615.0 });
    try expectChunkedInput(Num2, &.{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .float = -18446744073709551616.0 });
    try expectChunkedInput(Num2, &.{ 0x1b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ .integer = std.math.maxInt(i64) });
    try expectChunkedInput(U8OrFloat, &.{ 0x19, 0x01, 0x2c }, .{ .float = 300.0 });
    try expectChunkedInput(U8OrFloat, &.{0x20}, .{ .float = -1.0 });
    try expectChunkedInput(U8OrFloat, &.{ 0x18, 0xff }, .{ .integer = 255 });
}

test "a resumable read keeps text and bytes apart, and sizes its state by the frames a union holds" {
    try expectChunked(TextOrBlob, .{ .text = "some text" });
    try expectChunked(TextOrBlob, .{ .blob = .{ .bytes = "some bytes" } });
    // An untagged union is one frame and its payload's: a struct below it is the second, and nothing is held for the steps below.
    const PointDecoder = zerde.resumable.Decoder(PointOrNumber, .{}, chunk_read);
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@FieldType(@FieldType(@FieldType(PointDecoder, "reading"), "state"), "levels")).array.len);
}

test "a resumable read refuses what the whole strict read refuses, and a value no variant takes" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.UnexpectedType, readInChunks(IntOnly, arena, &.{ 0xf9, 0x40, 0x00 }, &.{1}));
    try std.testing.expectError(error.UnexpectedType, readInChunks(Num2, arena, &.{0xf6}, &.{}));
    try std.testing.expectError(error.UnexpectedTag, readInChunks(Num2, arena, &.{ 0xc1, 0x02 }, &.{1}));
    try std.testing.expectError(error.NonDeterministicEncoding, readInChunks(Num2, arena, &.{ 0xfb, 0x40, 0, 0, 0, 0, 0, 0, 0 }, &.{3}));
}

/// A value nested in `depth` one-element arrays, in `arena`.
fn nest(arena: std.mem.Allocator, depth: usize, innermost: Json) !Json {
    var current = innermost;
    for (0..depth) |_| {
        const items = try arena.alloc(Json, 1);
        items[0] = current;
        current = .{ .array = items };
    }
    return current;
}

test "a recursive untagged union reads to the depth the config allows, and no further" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The state holds a frame for each of the 128 arrays and each union around them, and one for the root union: 2 + 128 * 2.
    const JsonDecoder = zerde.resumable.Decoder(Json, .{}, chunk_read);
    try std.testing.expectEqual(@as(usize, 258), @typeInfo(@FieldType(@FieldType(@FieldType(JsonDecoder, "reading"), "state"), "levels")).array.len);
    const deepest = try nest(arena, 128, .none);
    const input = try deterministicBytes(Json, deepest);
    defer allocator.free(input);
    // The resumable cursor holds a frame for each union and for each array, which is the bound `frameCount` sets.
    const got = try readInChunks(Json, arena, input, &.{ 1, 64, 127 });
    try std.testing.expectEqualDeep(deepest, got);
    const whole = try readCbor(Json, chunk_read, input);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(deepest, whole);

    // A write refuses the 129th array, so the input is the deepest one inside one more.
    const too_deep_input = try std.mem.concat(arena, u8, &.{ "\x81", input });
    try std.testing.expectError(error.CborNestingTooDeep, readInChunks(Json, arena, too_deep_input, &.{5}));
    try std.testing.expectError(error.CborNestingTooDeep, readCbor(Json, chunk_read, too_deep_input));
    // JSON reads the same nesting, and refuses one more.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendNTimes(allocator, '[', 128);
    try text.appendSlice(allocator, "null");
    try text.appendNTimes(allocator, ']', 128);
    const from_json = try readJson(Json, .{}, text.items);
    defer zerde.free(allocator, from_json);
    try std.testing.expectEqualDeep(deepest, from_json);
}

/// What a resumable write of `value` gives in windows of `window_len` bytes.
fn writeInWindows(comptime Format: type, comptime T: type, comptime format_cfg: anytype, value: T, window_len: usize) ![]u8 {
    const W = zerde.resumable.Writer(Format, T, .{}, format_cfg);
    var writer = W.init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try writer.fill(value, window);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
    }
    return out.toOwnedSlice(allocator);
}

test "a resumable write of an untagged union is the whole write, in the smallest windows" {
    const list: Item = .{ .list = &.{ .{ .integer = 1 }, .{ .float = 2.0 }, .{ .text = "text of some length" }, .none } };
    const entries = [_]Items.Entry{
        .{ .key = "n", .value = .{ .scalar = .{ .float = -0.0 } } },
        .{ .key = "tags", .value = list },
    };
    const value: Items = .{ .entries = &entries };
    inline for (.{ .{ zerde.json, .{} }, .{ zerde.cbor, det } }) |pair| {
        const Format = pair[0];
        var whole: std.Io.Writer.Allocating = .init(allocator);
        defer whole.deinit();
        try zerde.serializeWith(Format, &whole.writer, value, .{}, pair[1]);
        const W = zerde.resumable.Writer(Format, Items, .{}, pair[1]);
        for ([_]usize{ W.min_window, W.min_window + 3, 4096 }) |window_len| {
            const got = try writeInWindows(Format, Items, pair[1], value, window_len);
            defer allocator.free(got);
            try std.testing.expectEqualSlices(u8, whole.written(), got);
        }
    }
}

const LongNamesTagged = union(enum) {
    a_variant_with_a_name_that_is_long_enough_to_matter_for_the_window: i64,
    another_variant_with_a_name_that_is_long_enough_to_matter_too: []const u8,
};

const LongNamesUntagged = union(enum) {
    a_variant_with_a_name_that_is_long_enough_to_matter_for_the_window: i64,
    another_variant_with_a_name_that_is_long_enough_to_matter_too: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "an untagged union has no names, so its window and its key buffer are smaller" {
    const tagged_window = zerde.resumable.Writer(zerde.json, LongNamesTagged, .{}, .{}).min_window;
    const untagged_window = zerde.resumable.Writer(zerde.json, LongNamesUntagged, .{}, .{}).min_window;
    try std.testing.expect(untagged_window < tagged_window);
    try std.testing.expectEqual(zerde.resumable.Writer(zerde.json, i64, .{}, .{}).min_window, untagged_window);

    const TaggedDecoder = zerde.resumable.Decoder(LongNamesTagged, .{}, chunk_read);
    const UntaggedDecoder = zerde.resumable.Decoder(LongNamesUntagged, .{}, chunk_read);
    const tagged_key = @typeInfo(@FieldType(@FieldType(@FieldType(TaggedDecoder, "reading"), "state"), "key")).array.len;
    const untagged_key = @typeInfo(@FieldType(@FieldType(@FieldType(UntaggedDecoder, "reading"), "state"), "key")).array.len;
    try std.testing.expect(tagged_key > 0);
    try std.testing.expectEqual(@as(usize, 0), untagged_key);
}

// ---- wire ----------------------------------------------------------------------------------------------------

const Region = struct {
    bytes: [65536]u8 align(16) = undefined,
    parts: [1][]const u8 = undefined,

    fn base(self: *Region) usize {
        return @intFromPtr(&self.bytes);
    }

    fn memory(self: *Region) wire.Memory {
        self.parts[0] = &self.bytes;
        return .{ .base = self.base(), .regions = &self.parts };
    }
};

const wire_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 8, .max_items = 64, .max_string_len = 16 } };

const Cell = struct {
    a: [128]u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Leaf = struct {
    cells: []const Cell,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .cells = .{ .max_len = 8 } } };
    pub fn check(self: Leaf) anyerror!void {
        _ = self;
    }
};

/// Every list is bounded by its own `max_len`, so what each level of nesting costs is in the bound and not in a shared budget.
const Ladder = union(enum) {
    leaf: u8,
    rungs: []const Ladder,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .rungs = .{ .max_len = 2 } } };
};

const checked_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 8, .max_string_len = 128 } };

const ladder_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 8, .max_string_len = 16 } };

/// A full binary tree of arrays, `depth` levels deep: two items in each array, which are the next arrays or, at the bottom, leaves.
fn ladder(arena: std.mem.Allocator, depth: usize) !Ladder {
    if (depth == 0) return .{ .leaf = 1 };
    const items = try arena.alloc(Ladder, 2);
    items[0] = try ladder(arena, depth - 1);
    items[1] = try ladder(arena, depth - 1);
    return .{ .rungs = items };
}

/// Five distinct unions in a chain, so the struct with a `check` is reachable only below four arrays: a bound that counted each union as
/// a level would not reach it within `max_depth`.
const Chain4 = union(enum) {
    leaf: Leaf,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

const Chain3 = union(enum) {
    next: []const Chain4,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

const Chain2 = union(enum) {
    next: []const Chain3,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

const Chain1 = union(enum) {
    next: []const Chain2,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

const Checked = union(enum) {
    next: []const Chain1,
    number: i64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

const TaggedWire = union(enum) { text: []const u8, number: i64 };

const UntaggedWire = union(enum) {
    text: []const u8,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "an untagged union has the layout of the tagged one, and the same region sizes" {
    try std.testing.expectEqual(@sizeOf(wire.Wire(TaggedWire)), @sizeOf(wire.Wire(UntaggedWire)));
    try std.testing.expectEqual(wire.sizes(.{ .whole = zerde.cbor }, TaggedWire, .{}, wire_read), wire.sizes(.{ .whole = zerde.cbor }, UntaggedWire, .{}, wire_read));
    const tagged = comptime wire.describe(TaggedWire, .{});
    const untagged = comptime wire.describe(UntaggedWire, .{});
    try std.testing.expectEqual(tagged.size, untagged.size);
    try std.testing.expectEqual(tagged.members.len, untagged.members.len);
}

test "a wire decode of the deepest value the config allows fits a region of exactly its sizes, and encodes back" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value = try nest(arena_state.allocator(), 8, .{ .text = "x" });
    const input = try deterministicBytes(Json, value);
    defer allocator.free(input);

    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, Json, .{}, wire_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decode(zerde.cbor, Json, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, wire_read);
    try std.testing.expect(decoded.used > 0 and decoded.used <= sizes.output);

    // The rebuild holds to the limits the read had, in an arena of exactly the bound.
    var encode_arena: [wire.encodeArenaSize(zerde.cbor, Json, .{}, wire_read)]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&encode_arena);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Json, &fixed, region.memory(), decoded.value, &again.writer, .{}, det, wire_read);
    try std.testing.expectEqualSlices(u8, input, again.written());

    // One level more is refused by the read, as it is for any type.
    const deeper = try nest(arena_state.allocator(), 9, .{ .text = "x" });
    const deeper_input = try deterministicBytes(Json, deeper);
    defer allocator.free(deeper_input);
    @memcpy(region.bytes[0..deeper_input.len], deeper_input);
    try std.testing.expectError(error.CborNestingTooDeep, wire.decode(zerde.cbor, Json, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..deeper_input.len], .{}, wire_read));
}

test "the bounds of an untagged union count each level of nesting once, in a decode and in the rebuild of an encode" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value = try ladder(arena_state.allocator(), 8);
    const input = try deterministicBytes(Ladder, value);
    defer allocator.free(input);

    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, Ladder, .{}, ladder_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decode(zerde.cbor, Ladder, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, ladder_read);
    try std.testing.expect(decoded.used <= sizes.output);

    var encode_arena: [wire.encodeArenaSize(zerde.cbor, Ladder, .{}, ladder_read)]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&encode_arena);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Ladder, &fixed, region.memory(), decoded.value, &again.writer, .{}, det, ladder_read);
    try std.testing.expectEqualSlices(u8, input, again.written());

    // A resumable decode of it, in a region of exactly its bound.
    const resumable_sizes = comptime wire.sizes(.resumable, Ladder, .{}, ladder_read);
    var decoder: wire.Resumable(Ladder, .{}, ladder_read) = .init(region.bytes[2048..][0..resumable_sizes.output], region.base());
    for (input) |byte| _ = try decoder.feed(&.{byte});
    try std.testing.expect((try decoder.finish()).used <= resumable_sizes.output);
}

test "the rebuild for a check below union nesting is in the output size" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Four arrays, then a struct, its list and the structs in it: seven containers, below the eight the config allows.
    const cells: [8]Cell = @splat(.{ .a = @splat(1) });
    const chain4: Chain4 = .{ .leaf = .{ .cells = &cells } };
    const chain3: Chain3 = .{ .next = try arena.dupe(Chain4, &.{chain4}) };
    const chain2: Chain2 = .{ .next = try arena.dupe(Chain3, &.{chain3}) };
    const chain1: Chain1 = .{ .next = try arena.dupe(Chain2, &.{chain2}) };
    const current: Checked = .{ .next = try arena.dupe(Chain1, &.{chain1}) };
    const input = try deterministicBytes(Checked, current);
    defer allocator.free(input);
    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, Checked, .{}, checked_read);
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decode(zerde.cbor, Checked, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, checked_read);
    try std.testing.expect(decoded.used <= sizes.output);
    // The check rebuilds the struct and its list outside what the read keeps, in the same region: without room for it the read fails.
    try std.testing.expectError(error.OutOfMemory, wire.decode(zerde.cbor, Checked, region.bytes[1024..][0..decoded.used], &scratch, region.base(), region.bytes[0..input.len], .{}, checked_read));
    // The same read, resumably, into a region of exactly its bound.
    const resumable_sizes = comptime wire.sizes(.resumable, Checked, .{}, checked_read);
    var decoder: wire.Resumable(Checked, .{}, checked_read) = .init(region.bytes[2048..][0..resumable_sizes.output], region.base());
    for (input) |byte| _ = try decoder.feed(&.{byte});
    const resumed = try decoder.finish();
    try std.testing.expect(resumed.used <= resumable_sizes.output);
}

test "an untagged union round-trips through the wire layout" {
    const input = [_]u8{ 0x63, 'a', 'b', 'c' };
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const decoded = try common.decodeArena(zerde.cbor, UntaggedWire, &arena, region.base(), region.bytes[0..input.len], .{}, wire_read);
    try std.testing.expectEqual(@as(u8, 0), decoded.tag);
    try std.testing.expectEqualStrings("abc", try region.memory().bytesOf(decoded.payload.text));
    const number = try common.decodeArena(zerde.cbor, UntaggedWire, &arena, region.base(), &.{0x07}, .{}, wire_read);
    try std.testing.expectEqual(@as(u8, 1), number.tag);
    try std.testing.expectEqual(@as(i64, 7), number.payload.number);
}
