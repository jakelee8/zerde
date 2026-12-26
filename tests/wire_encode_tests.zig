//! The size that a `check` and a wire encode need.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const deterministicBytes = support.deterministicBytes;
const check = support.check;
const wire = support.wire;
const Region = support.Region;
const rebuildPeak = support.rebuildPeak;

// ---- the arena a `check` needs --------------------------------------------------------------------------------

const CheckedLine = struct {
    name: []const u8,
    n: u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 } } };
};

/// A list whose typed element (24 bytes) is twice its wire element (12), so the rebuild of a `check` is the larger part of the arena.
const CheckedRows = struct {
    rows: []const CheckedLine,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 64 } } };
    pub fn check(self: CheckedRows) !void {
        for (self.rows) |row| if (row.n == 0) return error.EmptyRow;
    }
};

fn checkedRows(count: usize) [64]CheckedLine {
    var rows: [64]CheckedLine = undefined;
    for (&rows, 0..) |*row, index| row.* = .{ .name = "row", .n = if (index < count) @intCast(index + 1) else 0 };
    return rows;
}

/// The bytes a region must hold for a read that used `used` of it and then rebuilt `rows` typed elements for its `check`.
fn checkPeak(used: usize, rows: usize) usize {
    return std.mem.alignForward(usize, used, @alignOf(CheckedLine)) + rows * @sizeOf(CheckedLine);
}

test "the output region holds the rebuild a check needs, and no less than the read and the rebuild take" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    try std.testing.expect(@sizeOf(wire.Wire(CheckedLine)) * 2 == @sizeOf(CheckedLine));
    const rows = checkedRows(64);
    const value: CheckedRows = .{ .rows = &rows };
    const cbor_read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 500 } };
    const json_read = .{ .limits = .{ .max_string_len = 8, .max_items = 500 } };
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        const read = if (Format == zerde.cbor) cbor_read else json_read;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, value, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const sizes = comptime wire.regionSizes(Format, CheckedRows, .{}, read);
        // The input first, then the output region at an aligned address: every span is an offset into this one buffer.
        var region: Region = .{};
        const input = region.bytes[0..out.written().len];
        @memcpy(input, out.written());
        const output = region.bytes[std.mem.alignForward(usize, input.len, 16)..];
        var scratch: [1024]u8 = undefined;
        const decoded = try wire.decodeInto(Format, CheckedRows, output[0..sizes.output], scratch[0..sizes.scratch], region.base(), input, .{}, read);
        // The rebuild of all 64 rows follows the read, in the same region.
        const peak = checkPeak(decoded.used, 64);
        try std.testing.expect(peak <= sizes.output);
        // Without the rebuild's term the region is smaller than the peak: the read's own bytes and the slack are not enough.
        try std.testing.expect(decoded.used + 256 < peak);
        _ = try wire.decodeInto(Format, CheckedRows, output[0..peak], scratch[0..sizes.scratch], region.base(), input, .{}, read);
        try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, CheckedRows, output[0 .. peak - 1], scratch[0..sizes.scratch], region.base(), input, .{}, read));
        // `decode` into one arena: the sum of the two regions is enough.
        const total = comptime wire.maxArenaSize(Format, CheckedRows, .{}, read);
        try std.testing.expectEqual(sizes.output + sizes.scratch, total);
        var arena = std.heap.FixedBufferAllocator.init(output[0..total]);
        _ = try wire.decode(Format, CheckedRows, &arena, region.base(), input, .{}, read);
        // A check that fails is refused.
        const rejecting = checkedRows(63);
        out.clearRetainingCapacity();
        try zerde.serializeWith(Format, &out.writer, CheckedRows{ .rows = &rejecting }, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const bad_input = region.bytes[0..out.written().len];
        const bad_output = region.bytes[std.mem.alignForward(usize, bad_input.len, 16)..];
        @memcpy(bad_input, out.written());
        try std.testing.expectError(error.EmptyRow, wire.decodeInto(Format, CheckedRows, bad_output[0..sizes.output], scratch[0..sizes.scratch], region.base(), bad_input, .{}, read));
    }
}

test "the resumable regions hold the rebuild a check needs, at every cut of the input" {
    const rows = checkedRows(64);
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 500 } };
    const sizes = comptime wire.resumableRegionSizes(CheckedRows, .{}, read);
    const input = try deterministicBytes(CheckedRows, .{}, .{ .rows = &rows });
    defer allocator.free(input);
    var region: Region = .{};
    var peak: usize = 0;
    for (0..input.len + 1) |cut| {
        var decoder: wire.Resumable(CheckedRows, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        peak = checkPeak(decoded.used, 64);
        try std.testing.expect(peak <= sizes.output);
    }
    try std.testing.expect(sizes.output < peak + 256 + 12 * 64);
    // In a region of the peak the decode succeeds, and one byte less is refused, at any cut.
    var decoder: wire.Resumable(CheckedRows, .{}, read) = undefined;
    decoder.init(region.bytes[0..peak], region.base());
    _ = try decoder.feed(input);
    _ = try decoder.finish();
    decoder.init(region.bytes[0 .. peak - 1], region.base());
    try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
    // And the stream form, where the strings stay in the stream: its struct holds text, so it has no check here, but the sizes of a
    // type without one are the lists, as before.
    const bare = comptime wire.streamRegionSizes(struct {
        rows: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 64 } } };
    }, .{}, read);
    try std.testing.expect(bare.output < 64 * 4 + 3 + 256 + 1);
}

const CheckedRaw = struct {
    raw: zerde.cbor.Raw,
    labels: zerde.SortedMap(u8),
    count: u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 }, .labels = .{ .max_len = 4 } } };
    pub fn check(self: CheckedRaw) !void {
        // The item's own bytes, and the keys, which are copied into the output.
        if (!std.mem.eql(u8, self.raw.bytes, &.{ 0x82, 0x01, 0x02 })) return error.RawNotSeen;
        if (self.labels.entries.len != 2) return error.KeysNotSeen;
        if (!std.mem.eql(u8, self.labels.entries[0].key, "a") or !std.mem.eql(u8, self.labels.entries[1].key, "bb")) return error.KeysNotSeen;
    }
};

test "a check that reads only a Raw and a sorted map's keys works where the strings stay in the stream" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 50, .max_input_bytes = 200 } };
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "bb", .value = 2 } };
    const input = try deterministicBytes(CheckedRaw, .{}, .{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0x02 } }, .labels = .{ .entries = &entries }, .count = 3 });
    defer allocator.free(input);
    const sizes = comptime wire.streamRegionSizes(CheckedRaw, .{}, read);
    var region: Region = .{};
    for (0..input.len + 1) |cut| {
        var decoder: wire.StreamResumable(CheckedRaw, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expectEqual(@as(u32, 3), decoded.value.count);
    }
    // The same bytes with a key the check does not expect: the check does see them.
    var wrong = try allocator.dupe(u8, input);
    defer allocator.free(wrong);
    const at = std.mem.indexOf(u8, wrong, "bb").?;
    wrong[at + 1] = 'c';
    var decoder: wire.StreamResumable(CheckedRaw, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.KeysNotSeen, decoder.feed(wrong));
}

const CheckedPlain = struct {
    rows: []const CheckedLine,
    pub const serde = CheckedRows.serde;
};

/// `C` in each place a struct can be below the root of a type: a field, a list element, an optional, an array element, a union
/// payload and a sorted map's value.
fn CheckedBelow(comptime C: type) [6]type {
    const base = .{ .deny_unknown_fields = true };
    const Choice = union(enum) { a: C, b: u8 };
    return .{
        struct {
            held: C,
            pub const serde = base;
        },
        struct {
            held: []const C,
            pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .held = .{ .max_len = 2 } } };
        },
        struct {
            held: ?C,
            pub const serde = base;
        },
        struct {
            held: [2]C,
            pub const serde = base;
        },
        struct {
            held: Choice,
            pub const serde = base;
        },
        struct {
            held: zerde.SortedMap(C),
            pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .held = .{ .max_len = 2 } } };
        },
    };
}

test "the rebuild of a check is counted wherever the struct that declares it is" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 500 } };
    // 64 typed rows of 24 bytes, in an allocation that may need up to 7 bytes of padding.
    const rebuild = 64 * @sizeOf(CheckedLine) + @alignOf(CheckedLine) - 1;
    const checked = comptime CheckedBelow(CheckedRows);
    const plain = comptime CheckedBelow(CheckedPlain);
    inline for (checked, plain) |With, Without| {
        const with = comptime wire.regionSizes(zerde.cbor, With, .{}, read);
        const without = comptime wire.regionSizes(zerde.cbor, Without, .{}, read);
        try std.testing.expectEqual(without.output + rebuild, with.output);
        try std.testing.expectEqual(without.scratch, with.scratch);
        const resumable_with = comptime wire.resumableRegionSizes(With, .{}, read);
        const resumable_without = comptime wire.resumableRegionSizes(Without, .{}, read);
        try std.testing.expectEqual(resumable_without.output + rebuild, resumable_with.output);
    }
    // The largest rebuild bounds them all: two checks in one type cost the larger, not the sum.
    const Two = struct {
        first: CheckedRows,
        second: CheckedRows,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const TwoPlain = struct {
        first: CheckedPlain,
        second: CheckedPlain,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try std.testing.expectEqual(
        comptime wire.regionSizes(zerde.cbor, TwoPlain, .{}, read).output + rebuild,
        comptime wire.regionSizes(zerde.cbor, Two, .{}, read).output,
    );
}

const RebuildTags = struct {
    tags: []const []const u8,
    nums: []const u32,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .tags = .{ .max_len = 3, .elem = .{ .max_len = 8 } }, .nums = .{ .max_len = 4 } } };
};

const rebuild_serde = .{ .deny_unknown_fields = true, .fields = .{ .groups = .{ .max_len = 4 }, .labels = .{ .max_len = 2 } } };

const RebuildChoice = union(enum) { a: RebuildTags, b: RebuildTags, c: u8 };

const RebuildChecked = struct {
    groups: []const RebuildTags,
    opt: ?RebuildTags,
    pair: [2]RebuildTags,
    choice: RebuildChoice,
    labels: zerde.SortedMap(RebuildTags),
    pub const serde = rebuild_serde;
    pub fn check(self: RebuildChecked) !void {
        _ = self;
    }
};

const RebuildPlain = struct {
    groups: []const RebuildTags,
    opt: ?RebuildTags,
    pair: [2]RebuildTags,
    choice: RebuildChoice,
    labels: zerde.SortedMap(RebuildTags),
    pub const serde = rebuild_serde;
};

test "the rebuild of a check follows the typed layout of everything below the struct: lists in lists, arrays, optionals, unions and maps" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 500 } };
    const with = comptime wire.regionSizes(zerde.cbor, RebuildChecked, .{}, read);
    const without = comptime wire.regionSizes(zerde.cbor, RebuildPlain, .{}, read);
    // A list of text is a list of 16-byte slices that is rebuilt (3 of them); a list of u32 is not (it aliases).
    const tags = 3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1;
    const groups = 4 * @sizeOf(RebuildTags) + @alignOf(RebuildTags) - 1 + 4 * tags;
    const entry = 2 * @sizeOf(zerde.SortedMap(RebuildTags).Entry) + @alignOf(zerde.SortedMap(RebuildTags).Entry) - 1 + 2 * tags;
    // The groups, the optional, the two array elements, the union's payload (the most of its variants) and the map.
    try std.testing.expectEqual(groups + tags + 2 * tags + tags + entry, with.output - without.output);
    // A list that draws on the shared budget: each item takes its element and its padding.
    const Unbounded = struct {
        rows: []const CheckedLine,
        pub const serde = .{ .deny_unknown_fields = true };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const UnboundedPlain = struct {
        rows: []const CheckedLine,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const small = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 10 } };
    try std.testing.expectEqual(
        10 * (@sizeOf(CheckedLine) + @alignOf(CheckedLine)),
        comptime wire.regionSizes(zerde.cbor, Unbounded, .{}, small).output - wire.regionSizes(zerde.cbor, UnboundedPlain, .{}, small).output,
    );
    // A type that recurses through a list is charged down to `max_depth`, a list at depth 1, 3 and 5 here: the innermost is 2 rows
    // of 16 bytes, and each list above holds two of the rows below it.
    const Tree = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
        pub fn check(self: @This()) !void {
            _ = self;
        }
    };
    const TreePlain = struct {
        kids: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 2 } } };
    };
    const shallow = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 100, .max_depth = 5 } };
    const level = 2 * @sizeOf(Tree) + @alignOf(Tree) - 1;
    try std.testing.expectEqual(
        level + 2 * (level + 2 * level),
        comptime wire.regionSizes(zerde.cbor, Tree, .{}, shallow).output - wire.regionSizes(zerde.cbor, TreePlain, .{}, shallow).output,
    );
}

// ---- the arena of `encode` -------------------------------------------------------------------------------------

const EncPair = struct { a: u8, b: u8 };

/// Lists of lists of non-scalar elements, each list with a bound of its own.
const EncSet = struct {
    rows: []const []const EncPair,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 4, .elem = .{ .max_len = 4 } } } };
};

const enc_read = .{ .limits = .{ .max_string_len = 8, .max_items = 100 } };

/// A wire value of `EncSet` built in `region`: `rows` spans, each naming one array of `per_row` pairs (the same array, so they alias).
fn aliasedSet(region: *Region, arena: *std.heap.FixedBufferAllocator, rows: u32, per_row: u32) !wire.Wire(EncSet) {
    const pairs = try arena.allocator().alloc(wire.Wire(EncPair), per_row);
    for (pairs, 0..) |*pair, index| pair.* = .{ .a = @intCast(index), .b = 9 };
    const inner = try wire.spanOf(region.base(), std.mem.sliceAsBytes(pairs));
    const spans = try arena.allocator().alloc(wire.Span, rows);
    for (spans) |*span| span.* = .{ .offset = inner.offset, .len = per_row };
    const outer = try wire.spanOf(region.base(), std.mem.sliceAsBytes(spans));
    return .{ .rows = .{ .offset = outer.offset, .len = rows } };
}

test "encode takes no more of its arena than encodeArenaSize, and fails one byte short of what it takes" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    // Four rows of four pairs, as the bounds allow, built from typed values.
    const row = [_]EncPair{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 }, .{ .a = 5, .b = 6 }, .{ .a = 7, .b = 8 } };
    const value: EncSet = .{ .rows = &.{ &row, &row, &row, &row } };
    const w = try wire.toWire(EncSet, build.allocator(), region.base(), value);
    const mem = region.memory();
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        expected.clearRetainingCapacity();
        try zerde.serializeWith(Format, &expected.writer, value, .{}, .{});
        const bound = comptime wire.encodeArenaSize(Format, EncSet, .{}, enc_read);
        // The array of four slices (16 bytes each, 8-aligned), and the four arrays of four pairs of 2 bytes.
        const slices = 4 * @sizeOf([]const EncPair);
        const pairs = 4 * (4 * @sizeOf(EncPair));
        try std.testing.expectEqual(slices + @alignOf([]const EncPair) - 1 + pairs, bound);
        const peak = try rebuildPeak(EncSet, Format, enc_read, mem, w);
        try std.testing.expectEqual(slices + pairs, peak);
        const spare = region.bytes[4096..][0..8192];
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var exact = std.heap.FixedBufferAllocator.init(spare[0..peak]);
        try wire.encode(Format, EncSet, &exact, mem, w, &out.writer, .{}, .{}, enc_read);
        try std.testing.expectEqualSlices(u8, expected.written(), out.written());
        try std.testing.expectEqual(@as(usize, 0), exact.end_index);
        var short = std.heap.FixedBufferAllocator.init(spare[0 .. peak - 1]);
        out.clearRetainingCapacity();
        try std.testing.expectError(error.OutOfMemory, wire.encode(Format, EncSet, &short, mem, w, &out.writer, .{}, .{}, enc_read));
        // Nothing is written before the rebuild is whole.
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
    }
}

test "encode refuses a wire value that the limits of the read would not build" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..8192]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A list longer than its max_len, the outer one and an inner one.
    const long_inner = try aliasedSet(&region, &build, 1, 5);
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, EncSet, &spare, mem, long_inner, &out.writer, .{}, .{}, enc_read));
    const long_outer = try aliasedSet(&region, &build, 5, 1);
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, EncSet, &spare, mem, long_outer, &out.writer, .{}, .{}, enc_read));
    // A rebuild without the limits takes them, as a read of an unbounded type would.
    var plain: [8192]u8 = undefined;
    var plain_arena = std.heap.FixedBufferAllocator.init(&plain);
    try std.testing.expectEqual(@as(usize, 5), (try wire.fromWire(EncSet, null, plain_arena.allocator(), mem, long_outer)).rows.len);
    // Spans that alias: 4 rows naming one array of 4 pairs rebuild 4 + 16 elements, though the wire value holds 4 stored.
    const aliased = try aliasedSet(&region, &build, 4, 4);
    const tight = .{ .limits = .{ .max_string_len = 8, .max_items = 19 } };
    try std.testing.expectError(error.TooManyItems, wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, tight));
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, enc_read);
    out.clearRetainingCapacity();
    const exactly = .{ .limits = .{ .max_string_len = 8, .max_items = 20 } };
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, exactly);
    // The depth is given back as each container closes: 4 rows of 4 pairs are 4 levels, whatever their number.
    out.clearRetainingCapacity();
    try wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 100, .max_depth = 4 } });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncSet, &spare, mem, aliased, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 100, .max_depth = 3 } }));
    // The arena is put back after a refusal.
    try std.testing.expectEqual(@as(usize, 0), spare.end_index);
}

const EncNode = struct {
    kids: []const EncNode,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 1 } } };
};

/// A chain of `count` nodes in `region`, the last with no kids.
fn nodeChain(region: *Region, arena: *std.heap.FixedBufferAllocator, count: usize) !wire.Wire(EncNode) {
    var next: wire.Wire(EncNode) = .{ .kids = .{ .offset = 0, .len = 0 } };
    for (1..count) |_| {
        const node = try arena.allocator().alloc(wire.Wire(EncNode), 1);
        node[0] = next;
        const span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(node));
        next = .{ .kids = .{ .offset = span.offset, .len = 1 } };
    }
    return next;
}

test "encode refuses nesting past max_depth with the format's own error, also for a span that names its own container" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..16384]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A node is a struct and its list of kids: two containers. Four nodes fit 8 levels, five do not; the root counts as the first.
    const four = try nodeChain(&region, &build, 4);
    const five = try nodeChain(&region, &build, 5);
    const eight = .{ .limits = .{ .max_depth = 8 } };
    try wire.encode(zerde.json, EncNode, &spare, mem, four, &out.writer, .{}, .{}, eight);
    try std.testing.expectEqualStrings("{\"kids\":[{\"kids\":[{\"kids\":[{\"kids\":[]}]}]}]}", out.written());
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncNode, &spare, mem, five, &out.writer, .{}, .{}, eight));
    try std.testing.expectError(error.CborNestingTooDeep, wire.encode(zerde.cbor, EncNode, &spare, mem, five, &out.writer, .{}, .{}, eight));
    try std.testing.expectEqual(@as(usize, 0), spare.end_index);
    // The same nesting is where a read stops: four nodes of JSON read at 8 levels, five do not.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"kids\":[{\"kids\":[{\"kids\":[{\"kids\":[]}]}]}]}");
    const text = json.written();
    @memcpy(region.bytes[8192..][0..text.len], text);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[16384..][0..8192]);
    _ = try wire.decode(zerde.json, EncNode, &arena, region.base(), region.bytes[8192..][0..text.len], .{}, .{ .limits = .{ .max_depth = 8 } });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.decode(zerde.json, EncNode, &arena, region.base(), region.bytes[8192..][0..text.len], .{}, .{ .limits = .{ .max_depth = 7 } }));
    // A node whose kids are the array that holds it: the recursion ends at the limit, at the default and at a small one.
    const self_array = try build.allocator().alloc(wire.Wire(EncNode), 1);
    const self_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(self_array));
    self_array[0] = .{ .kids = .{ .offset = self_span.offset, .len = 1 } };
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, EncNode, &spare, mem, self_array[0], &out.writer, .{}, .{}, .{}));
    try std.testing.expectError(error.CborNestingTooDeep, wire.encode(zerde.cbor, EncNode, &spare, mem, self_array[0], &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 3 } }));
    // A sorted map is one container, and its entries are not: the struct, the map and the inner map are 3 levels, as a read counts them.
    const Nested = struct {
        m: zerde.SortedMap(zerde.SortedMap(u8)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2, .elem = .{ .max_len = 2 } } } };
    };
    const maps = "{\"m\":{\"a\":{\"x\":1}}}";
    @memcpy(region.bytes[8192..][0..maps.len], maps);
    arena.reset();
    const decoded = try wire.decode(zerde.json, Nested, &arena, region.base(), region.bytes[8192..][0..maps.len], .{}, .{ .limits = .{ .max_depth = 3, .max_items = 20 } });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.decode(zerde.json, Nested, &arena, region.base(), region.bytes[8192..][0..maps.len], .{}, .{ .limits = .{ .max_depth = 2, .max_items = 20 } }));
    out.clearRetainingCapacity();
    try wire.encode(zerde.json, Nested, &spare, mem, decoded, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 3, .max_items = 20 } });
    try std.testing.expectEqualStrings(maps, out.written());
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Nested, &spare, mem, decoded, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 2, .max_items = 20 } }));
}

test "a scalar list needs no bound for encode, and is held to its max_len" {
    const Scalars = struct {
        xs: []const u32,
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 2 } } };
    };
    // The scalar list aliases and costs nothing; the list of text is rebuilt (two slices of 16 bytes) and has a bound.
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf([]const u8) + @alignOf([]const u8) - 1), comptime wire.encodeArenaSize(zerde.json, Scalars, .{}, .{}));
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    // Everything a span names is in the region.
    const xs = try build.allocator().dupe(u32, &.{ 1, 2, 3 });
    const names = [_][]const u8{ try build.allocator().dupe(u8, "a"), try build.allocator().dupe(u8, "b") };
    const w = try wire.toWire(Scalars, build.allocator(), region.base(), .{ .xs = xs, .names = &names });
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..1024]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{});
    try std.testing.expectEqualStrings("{\"xs\":[1,2,3],\"names\":[\"a\",\"b\"]}", out.written());
    // The scalar list is not rebuilt, so it is not counted: the two names fill a budget of two.
    try wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 2 } });
    try std.testing.expectError(error.TooManyItems, wire.encode(zerde.json, Scalars, &spare, region.memory(), w, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 1 } }));
    var long = w;
    long.names.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Scalars, &spare, region.memory(), long, &out.writer, .{}, .{}, .{}));
    // A scalar list is held to its max_len as well.
    const Capped = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 2 } } };
    };
    const capped = try wire.toWire(Capped, build.allocator(), region.base(), .{ .xs = xs });
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Capped, &spare, region.memory(), capped, &out.writer, .{}, .{}, .{}));
}

const DepthLeaf = struct {
    names: []const []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 3 } } };
};

const DepthLeafChecked = struct {
    names: []const []const u8,
    pub const serde = DepthLeaf.serde;
    pub fn check(self: DepthLeafChecked) !void {
        _ = self;
    }
};

test "a sorted map is one level for the sizes too: what is below it within max_depth is counted" {
    // The root, the map, the checked struct: three levels. The list of text in it is not a container.
    const Checked = struct {
        m: zerde.SortedMap(DepthLeafChecked),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 1 } } };
    };
    const Plain = struct {
        m: zerde.SortedMap(DepthLeaf),
        pub const serde = Checked.serde;
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 100, .max_depth = 3 } };
    try std.testing.expectEqual(
        3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1,
        comptime wire.regionSizes(zerde.cbor, Checked, .{}, read).output - wire.regionSizes(zerde.cbor, Plain, .{}, read).output,
    );
    // The arena of encode holds the list of text below two maps, at the fifth level: the root, two maps, the struct and its list.
    const Deep = struct {
        m: zerde.SortedMap(zerde.SortedMap(DepthLeaf)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 1, .elem = .{ .max_len = 1 } } } };
    };
    const text = "{\"m\":{\"a\":{\"b\":{\"names\":[\"x\",\"y\",\"z\"]}}}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..text.len], text);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[256..][0..4096]);
    const cfg = .{ .limits = .{ .max_string_len = 8, .max_items = 40, .max_depth = 5 } };
    const decoded = try wire.decode(zerde.json, Deep, &arena, region.base(), region.bytes[0..text.len], .{}, cfg);
    const peak = try rebuildPeak(Deep, zerde.json, cfg, region.memory(), decoded);
    try std.testing.expect(peak >= 3 * @sizeOf([]const u8));
    // One entry in each map, and the bounds of the field reach the entries of the map inside (its `elem`): all of it is counted.
    const outer = @sizeOf(zerde.SortedMap(zerde.SortedMap(DepthLeaf)).Entry) + @alignOf(zerde.SortedMap(zerde.SortedMap(DepthLeaf)).Entry) - 1;
    const inner = @sizeOf(zerde.SortedMap(DepthLeaf).Entry) + @alignOf(zerde.SortedMap(DepthLeaf).Entry) - 1;
    const names = 3 * @sizeOf([]const u8) + @alignOf([]const u8) - 1;
    try std.testing.expectEqual(outer + inner + names, comptime wire.encodeArenaSize(zerde.json, Deep, .{}, cfg));
    try std.testing.expect(peak <= outer + inner + names);
}

const EncChoice = union(enum) {
    pairs: []const EncPair,
    none,
    pub const serde = .{ .fields = .{ .pairs = .{ .max_len = 2 } } };
};

test "encode counts an array and a union as containers, and holds a union's payload and a sorted map's elements to their bounds" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..4096]);
    const mem = region.memory();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[4096..][0..8192]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // The struct, the array and its element struct: three levels. The same levels a read counts.
    const Arrayed = struct { pair: [1]EncPair };
    const arrayed: wire.Wire(Arrayed) = .{ .pair = .{.{ .a = 1, .b = 2 }} };
    try wire.encode(zerde.json, Arrayed, &spare, mem, arrayed, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 3 } });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Arrayed, &spare, mem, arrayed, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 2 } }));
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(Arrayed, allocator, "{\"pair\":[{\"a\":1,\"b\":2}]}", .{}, .{ .limits = .{ .max_depth = 2 } }));
    // The struct, the union's one-entry map and its payload: three levels.
    const Chosen = struct { choice: EncChoice };
    const pairs = try build.allocator().dupe(wire.Wire(EncPair), &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 }, .{ .a = 5, .b = 6 } });
    const span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(pairs));
    var chosen: wire.Wire(Chosen) = std.mem.zeroes(wire.Wire(Chosen));
    chosen.choice.tag = 0;
    chosen.choice.payload.pairs = .{ .offset = span.offset, .len = 2 };
    try wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 4 } });
    try std.testing.expectError(error.JsonNestingTooDeep, wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 3 } }));
    // The payload is a list of its variant's bound.
    chosen.choice.payload.pairs.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Chosen, &spare, mem, chosen, &out.writer, .{}, .{}, .{ .limits = .{ .max_depth = 4, .max_items = 10 } }));
    // A sorted map's entries are held to the bound of the field that holds the map, and its values to the `elem` bound.
    const Nested = struct {
        m: zerde.SortedMap(zerde.SortedMap(u8)),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2, .elem = .{ .max_len = 2 } } } };
    };
    const SmallEntry = zerde.SortedMap(u8).Entry;
    const LargeEntry = zerde.SortedMap(zerde.SortedMap(u8)).Entry;
    const keys = try build.allocator().dupe(u8, "abc");
    const small_entries = try build.allocator().alloc(wire.Wire(SmallEntry), 3);
    for (small_entries, 0..) |*entry, index| entry.* = .{ .key = try wire.spanOf(region.base(), keys[index..][0..1]), .value = 1 };
    const small_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(small_entries));
    const large_entries = try build.allocator().alloc(wire.Wire(LargeEntry), 3);
    for (large_entries, 0..) |*entry, index| entry.* = .{ .key = try wire.spanOf(region.base(), keys[index..][0..1]), .value = .{ .entries = .{ .offset = small_span.offset, .len = 1 } } };
    const large_span = try wire.spanOf(region.base(), std.mem.sliceAsBytes(large_entries));
    const limits = .{ .limits = .{ .max_depth = 8, .max_items = 100 } };
    var maps: wire.Wire(Nested) = .{ .m = .{ .entries = .{ .offset = large_span.offset, .len = 2 } } };
    try wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits);
    maps.m.entries.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits));
    maps.m.entries.len = 2;
    for (large_entries) |*entry| entry.value.entries.len = 3;
    try std.testing.expectError(error.LengthOutOfBounds, wire.encode(zerde.json, Nested, &spare, mem, maps, &out.writer, .{}, .{}, limits));
}
