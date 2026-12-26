//! The fixed layout of `zerde.wire` and a decode into it.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const WireEffect = support.WireEffect;
const WireMsg = support.WireMsg;
const sampleMsg = support.sampleMsg;
const Opt = support.Opt;
const check = support.check;
const wire = support.wire;
const Region = support.Region;

// ---- fixed-layout wire types generated from a schema ------------------------------------------------------

/// The limits `WireMsg` needs for an arena bound: its bytes are bounded by field, strings by the config.
const wire_read_cfg = .{ .limits = .{ .max_string_len = 64, .max_items = 256 } };

test "a wire type has the layout of C, and describe says where every member is" {
    const W = wire.Wire(WireMsg);
    const node = comptime wire.describe(WireMsg, .{});
    try std.testing.expectEqual(@as(usize, @sizeOf(W)), node.size);
    try std.testing.expectEqual(@as(usize, @offsetOf(W, "effects")), node.members[1].offset);
    try std.testing.expectEqual(@as(usize, @offsetOf(W, "pair")), node.members[3].offset);
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(wire.Span));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(wire.Span, "len"));
    // The union: tag at 0 and the payload after it.
    const Effect = wire.Wire(WireEffect);
    const effect = comptime wire.describe(WireEffect, .{});
    try std.testing.expectEqual(@as(usize, @offsetOf(Effect, "payload")), effect.value_offset);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Effect, "tag"));
    try std.testing.expectEqual(@as(usize, 3), effect.members.len);
    try std.testing.expectEqual(@as(usize, 0), effect.members[2].node.size);
    try std.testing.expectEqualStrings("delete", effect.members[1].wire.text);
    // An optional is a presence byte, then the value.
    const opt = comptime wire.describe(?u32, .{});
    try std.testing.expectEqual(@as(usize, 4), opt.value_offset);
    try std.testing.expectEqual(@as(usize, 8), opt.size);
    // A union with no payload at all still has a payload member, so tag and payload are always there.
    const Bare = union(enum) { a, b };
    try std.testing.expect(@hasField(wire.Wire(Bare), "payload"));
}

test "an enum is an integer of a width an extern struct accepts, whatever its tag type is" {
    // enum { a, b, c } has the tag type u2, which an extern struct refuses; negative values are signed.
    const Small = enum { a, b, c };
    const Neg = enum(i16) { down = -3, up = 5 };
    const Wide = enum(u32) { big = 70000 };
    const Holder = struct { s: Small, n: Neg, w: Wide, count: u32 };
    try std.testing.expect(wire.Wire(Small) == u8);
    try std.testing.expect(wire.Wire(Neg) == i8);
    try std.testing.expect(wire.Wire(Wide) == u32);
    const node = comptime wire.describe(Holder, .{});
    try std.testing.expectEqual(@as(usize, 4), node.members[3].offset - node.members[2].offset);
    var arena_buffer: [256]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&arena_buffer);
    var region: Region = .{};
    const mem = region.memory();
    const w = try wire.toWire(Holder, arena.allocator(), mem.base, .{ .s = .c, .n = .down, .w = .big, .count = 1 });
    try std.testing.expectEqual(@as(u8, 2), w.s);
    try std.testing.expectEqual(@as(i8, -3), w.n);
    const back = try wire.fromWire(Holder, null, arena.allocator(), mem, w);
    try std.testing.expectEqual(Small.c, back.s);
    try std.testing.expectEqual(Neg.down, back.n);
    // A value that is no variant, including one that does not fit the tag type.
    var bad = w;
    bad.s = 3;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
    // 4 does not fit the two bits of Small's tag type, though its low bits name a variant.
    bad = w;
    bad.s = 4;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
    bad = w;
    bad.n = 100;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Holder, null, arena.allocator(), mem, bad));
}

fn expectSampleDecoded(mem: wire.Memory, w: wire.Wire(WireMsg)) !void {
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &w.id);
    try std.testing.expectEqual(@as([2]u16, .{ 5, 6 }), w.pair);
    try std.testing.expectEqual(@as(u8, 1), w.first.present);
    try std.testing.expectEqual(@as(u8, 2), w.first.value.tag);
    // The effects span points at four contiguous wire effects.
    try std.testing.expectEqual(@as(u32, 4), w.effects.len);
    const Effect = wire.Wire(WireEffect);
    const effects = try mem.listOf(Effect, w.effects);
    try std.testing.expectEqual(@as(u8, 0), effects[0].tag);
    const put = effects[0].payload.put;
    try std.testing.expectEqualStrings("k1", try mem.bytesOf(put.key));
    try std.testing.expectEqualStrings("note", try mem.bytesOf(put.kind));
    try std.testing.expectEqual(@as(u64, 9), put.revision);
    try std.testing.expectEqualStrings("m", try mem.bytesOf(put.meta));
    try std.testing.expectEqual(@as(u8, 1), put.note.present);
    try std.testing.expectEqualStrings("n", try mem.bytesOf(put.note.value));
    try std.testing.expectEqual(@as(u8, 7), put.level);
    try std.testing.expectEqual(@as(f32, 0.5), put.ratio);
    try std.testing.expectEqual(@as(u8, 1), put.flag);
    try std.testing.expectEqual(@as(u8, 1), effects[1].tag);
    try std.testing.expectEqualStrings("gone", try mem.bytesOf(effects[1].payload.delete));
    try std.testing.expectEqual(@as(u8, 2), effects[2].tag);
    try std.testing.expectEqual(@as(u8, 0), effects[3].payload.put.note.present);
    try std.testing.expectEqual(@as(f32, -1), effects[3].payload.put.ratio);
    // Arrays of arrays: spans of spans.
    try std.testing.expectEqual(@as(u32, 3), w.grid.len);
    const grid = try mem.listOf(wire.Span, w.grid);
    try std.testing.expectEqual(@as(u32, 2), grid[0].len);
    try std.testing.expectEqual(@as(u32, 0), grid[1].len);
    const inner = try mem.listOf(u16, grid[0]);
    try std.testing.expectEqual(@as(u16, 2), inner[1]);
}

test "a message decodes into its wire layout, in CBOR and in JSON, and encodes back to the same bytes" {
    const msg = sampleMsg();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const write_cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
        try zerde.serializeWith(Format, &out.writer, msg, .{}, write_cfg);
        var region: Region = .{};
        const len = out.written().len;
        @memcpy(region.bytes[0..len], out.written());
        var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
        const read_cfg = if (Format == zerde.cbor) .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 256 } } else wire_read_cfg;
        const w = try wire.decode(Format, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, read_cfg);
        const mem = region.memory();
        try expectSampleDecoded(mem, w);

        // And back: the same bytes.
        var again: std.Io.Writer.Allocating = .init(allocator);
        defer again.deinit();
        var scratch: [4096]u8 = undefined;
        var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
        try wire.encode(Format, WireMsg, &scratch_arena, mem, w, &again.writer, .{}, write_cfg, read_cfg);
        try std.testing.expectEqualSlices(u8, out.written(), again.written());
        // The scratch arena is put back.
        try std.testing.expectEqual(@as(usize, 0), scratch_arena.end_index);
    }
}

fn repeatText(w: *std.Io.Writer, text: []const u8, count: usize) !void {
    for (0..count) |_| try w.writeAll(text);
}

test "the arena bound holds for the worst input, escapes and all, and a decode puts the arena back on an error" {
    const bound = comptime wire.maxArenaSize(zerde.json, WireMsg, .{}, wire_read_cfg);
    // Four put effects with the longest strings the bounds allow, escaped in JSON so each is copied.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    const w = &json.writer;
    try w.writeAll("{\"id\":\"abcd\",\"effects\":[");
    for (0..4) |index| {
        if (index != 0) try w.writeAll(",");
        try w.writeAll("{\"put\":{\"key\":\"");
        try repeatText(w, "\\n", 4);
        try w.writeAll("\",\"kind\":\"");
        try repeatText(w, "\\t", 8);
        try w.writeAll("\",\"revision\":1,\"meta\":\"");
        try repeatText(w, "\\n", 8);
        try w.writeAll("\",\"note\":\"");
        try repeatText(w, "\\r", 4);
        try w.writeAll("\",\"level\":7,\"ratio\":1.5,\"flag\":true}}");
    }
    try w.writeAll("],\"grid\":[[1,2,3,4],[1,2,3,4],[1,2,3,4]],\"pair\":[1,2],\"first\":{\"put\":{\"key\":\"a\",\"kind\":\"b\",\"revision\":1,\"meta\":\"c\",\"level\":1,\"ratio\":0,\"flag\":false}}}");
    var region: Region = .{};
    const len = json.written().len;
    try std.testing.expect(len + bound < region.bytes.len);
    @memcpy(region.bytes[0..len], json.written());
    // Exactly the bound is enough.
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..][0..bound]);
    const decoded = try wire.decode(zerde.json, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, wire_read_cfg);
    try std.testing.expectEqual(@as(u32, 4), decoded.effects.len);
    try std.testing.expect(arena.end_index <= bound);
    // The escaped strings are in the arena, not the input, and the whole of it is reachable through the memory.
    const effects = try region.memory().listOf(wire.Wire(WireEffect), decoded.effects);
    const key = try region.memory().bytesOf(effects[0].payload.put.key);
    try std.testing.expectEqualStrings("\n\n\n\n", key);
    try std.testing.expect(@intFromPtr(key.ptr) >= @intFromPtr(&region.bytes[len]));

    // A failed decode leaves the arena as it found it.
    arena.reset();
    _ = try arena.allocator().alloc(u8, 8);
    const before = arena.end_index;
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.json, WireMsg, &arena, region.base(), "{\"id\":\"abcd\",\"effects\":[\"noop\",\"noop\",\"noop\",\"noop\",\"noop\"],\"grid\":[],\"pair\":[1,2]}", .{}, wire_read_cfg));
    try std.testing.expectEqual(before, arena.end_index);
}

test "a list of scalars is not copied into the wire layout" {
    const Scalars = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 100 } } };
    };
    var region: Region = .{};
    const input = "{\"xs\":[1,2,3]}";
    @memcpy(region.bytes[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    const w = try wire.decode(zerde.json, Scalars, &arena, region.base(), region.bytes[0..input.len], .{}, .{});
    // The span points at the array the typed read made, and nothing else was allocated for it.
    const xs = try region.memory().listOf(u32, w.xs);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, xs);
    // The conversions copy nothing for it, either way.
    const values = [_]u32{ 4, 5, 6 };
    var scratch: [64]u8 align(16) = undefined;
    var none = std.heap.FixedBufferAllocator.init(&scratch);
    const span = try wire.toWire([]const u32, none.allocator(), @intFromPtr(&values), &values);
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 3 }, span);
    const back = try wire.fromWire([]const u32, null, none.allocator(), .{ .base = @intFromPtr(&values), .regions = &.{std.mem.sliceAsBytes(&values)} }, span);
    try std.testing.expectEqual(@intFromPtr(&values), @intFromPtr(back.ptr));
    try std.testing.expectEqual(@as(usize, 0), none.end_index);
    // And the arena bound counts only the typed array: the capacities an array list grows through (33, 83 and 158 items
    // of 4 bytes, each with up to 3 bytes of alignment), the copy to its exact size, and the slack.
    try std.testing.expectEqual(@as(usize, 1764), wire.maxArenaSize(zerde.json, Scalars, .{}, .{}));
}

// ---- the wire decode is the typed walk, with no typed value between ---------------------------------------

const WireChecked = struct {
    lo: u8,
    label: []const u8,
    hi: u8 = 9,
    tail: ?u8,
    opts: []const ?u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .label = .{ .max_len = 8 }, .opts = .{ .max_len = 4 } } };

    pub fn check(self: WireChecked) error{Invalid}!void {
        if (self.lo > self.hi) return error.Invalid;
    }
};

fn decodeChecked(arena: *std.heap.FixedBufferAllocator, region: *Region, input: []const u8) !wire.Wire(WireChecked) {
    @memcpy(region.bytes[0..input.len], input);
    return wire.decode(zerde.json, WireChecked, arena, region.base(), region.bytes[0..input.len], .{}, .{});
}

test "wire.decode applies the typed layer's rules: defaults, optionals, a struct's check, unknown, repeated and missing fields" {
    var region: Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    // A default fills `hi`, an absent optional is absent.
    const ok = try decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[]}");
    try std.testing.expectEqual(@as(u8, 1), ok.lo);
    try std.testing.expectEqual(@as(u8, 9), ok.hi);
    try std.testing.expectEqual(@as(u8, 0), ok.tail.present);
    try std.testing.expectEqualStrings("x", try region.memory().bytesOf(ok.label));
    const named = try decodeChecked(&arena, &region, "{\"tail\":4,\"lo\":2,\"label\":\"y\",\"hi\":3,\"opts\":[]}");
    try std.testing.expectEqual(@as(u8, 1), named.tail.present);
    try std.testing.expectEqual(@as(u8, 4), named.tail.value);
    try std.testing.expectEqual(@as(u8, 3), named.hi);

    // `check` is the type's own, called on the struct as the typed layer would have built it (its list of optionals
    // is rebuilt for the call), and its error is returned; the arena it rebuilt the struct in is handed back at
    // once, so the decode holds the wire list only, and a failed decode puts the arena back as it was.
    arena.reset();
    const before = arena.end_index;
    try std.testing.expectError(error.Invalid, decodeChecked(&arena, &region, "{\"lo\":10,\"label\":\"x\",\"opts\":[1,null]}"));
    try std.testing.expectEqual(before, arena.end_index);
    _ = try decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[1,null]}");
    try std.testing.expectEqual(before + 2 * @sizeOf(wire.Opt(u8)), arena.end_index);

    try std.testing.expectError(error.UnknownField, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[],\"z\":1}"));
    try std.testing.expectError(error.DuplicateField, decodeChecked(&arena, &region, "{\"lo\":1,\"lo\":2,\"label\":\"x\",\"opts\":[]}"));
    try std.testing.expectError(error.MissingField, decodeChecked(&arena, &region, "{\"lo\":1,\"opts\":[]}"));
    try std.testing.expectError(error.LengthOutOfBounds, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"123456789\",\"opts\":[]}"));
    try std.testing.expectError(error.LengthOutOfBounds, decodeChecked(&arena, &region, "{\"lo\":1,\"label\":\"x\",\"opts\":[1,1,1,1,1]}"));
}

const WireList = struct {
    effects: []const WireEffect,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .effects = .{ .max_len = 8 } } };
};

test "a strict decode of a list of unions allocates the wire array and nothing else" {
    const input = [_]u8{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x83, 0x64, 'n', 'o', 'o', 'p', 0x64, 'n', 'o', 'o', 'p', 0x64, 'n', 'o', 'o', 'p' };
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], &input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 16, .max_string_len = 64 } };
    const w = try wire.decode(zerde.cbor, WireList, &arena, region.base(), region.bytes[0..input.len], .{}, cfg);
    try std.testing.expectEqual(@as(u32, 3), w.effects.len);
    // The three elements, at their wire size: no typed array before them (a typed `WireEffect` is larger than its
    // wire form, and the decode used to hold both).
    try std.testing.expectEqual(3 * @sizeOf(wire.Wire(WireEffect)), arena.end_index);
    const effects = try region.memory().listOf(wire.Wire(WireEffect), w.effects);
    for (effects) |effect| try std.testing.expectEqual(@as(u8, 2), effect.tag);
    try std.testing.expect(arena.end_index <= comptime wire.maxArenaSize(zerde.cbor, WireList, .{}, cfg));
}

// ---- a decode into the caller's regions, with scratch of a size known at compile time -------------------------

test "decodeInto gives the value of decode, with regions of exactly regionSizes and no allocator" {
    const msg = sampleMsg();
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const write_cfg = if (Format == zerde.cbor) .{ .deterministic = true } else .{};
        try zerde.serializeWith(Format, &out.writer, msg, .{}, write_cfg);
        const read_cfg = if (Format == zerde.cbor) .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 256 } } else wire_read_cfg;
        const sizes = comptime wire.regionSizes(Format, WireMsg, .{}, read_cfg);
        // The two regions are the one arena of `maxArenaSize`, and a strict CBOR read and a JSON read keep no scratch.
        try std.testing.expectEqual(wire.maxArenaSize(Format, WireMsg, .{}, read_cfg), sizes.output + sizes.scratch);
        try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
        var region: Region = .{};
        const len = out.written().len;
        @memcpy(region.bytes[0..len], out.written());
        var scratch: [sizes.scratch]u8 align(16) = undefined;
        const decoded = try wire.decodeInto(Format, WireMsg, region.bytes[1024..][0..sizes.output], &scratch, region.base(), region.bytes[0..len], .{}, read_cfg);
        try expectSampleDecoded(region.memory(), decoded.value);
        try std.testing.expect(decoded.used > 0 and decoded.used <= sizes.output);
        // The same value as the allocator form gives, and the same bytes written back.
        var arena = std.heap.FixedBufferAllocator.init(region.bytes[16384..]);
        const same = try wire.decode(Format, WireMsg, &arena, region.base(), region.bytes[0..len], .{}, read_cfg);
        try std.testing.expectEqual(arena.end_index, decoded.used);
        try std.testing.expectEqual(same.effects.len, decoded.value.effects.len);
        // An output region one byte short is refused, not overrun.
        try std.testing.expectError(error.OutOfMemory, wire.decodeInto(Format, WireMsg, region.bytes[1024..][0 .. decoded.used - 1], &scratch, region.base(), region.bytes[0..len], .{}, read_cfg));
    }
}

const RawBox = struct {
    r: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
};

test "what a lenient CBOR read keeps goes to the scratch region, which is free afterwards, and the output takes none of it" {
    const sizes = comptime wire.regionSizes(zerde.cbor, RawBox, .{}, .{});
    try std.testing.expectEqual(wire.maxArenaSize(zerde.cbor, RawBox, .{}, .{}), sizes.output + sizes.scratch);
    try std.testing.expectEqual(@as(usize, 256), sizes.output);
    try std.testing.expect(sizes.scratch > 100_000);
    // A raw item of 130 integer keys in descending order: a lenient read records every key to find a repeat.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'r', 0xb8, 130 });
    for (0..130) |index| try input.appendSlice(allocator, &.{ 0x18, @as(u8, @intCast(153 - index)), 0x00 });
    var region: [4096]u8 align(16) = undefined;
    @memcpy(region[0..input.items.len], input.items);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{});
    try std.testing.expectEqual(@as(usize, 0), decoded.used);
    try std.testing.expectEqual(@as(u32, @intCast(input.items.len - 3)), decoded.value.r.len);
    // The scratch is what a read of that item needs: too little is OutOfMemory, and the output is untouched by it.
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], scratch[0..64], @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // A repeat is found through the records, as before.
    input.items[input.items.len - 2] = 0x99;
    @memcpy(region[0..input.items.len], input.items);
    try std.testing.expectError(error.DuplicateField, wire.decodeInto(zerde.cbor, RawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // A strict read needs none.
    try std.testing.expectEqual(@as(usize, 0), wire.regionSizes(zerde.cbor, RawBox, .{}, strict).scratch);
}

const JsonRawBox = struct {
    r: zerde.json.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
};

test "a json.Raw read keeps the names of its objects in the scratch region, as much as regionSizes says, and refuses a repeat" {
    const sizes = comptime wire.regionSizes(zerde.json, JsonRawBox, .{}, .{});
    try std.testing.expectEqual(wire.maxArenaSize(zerde.json, JsonRawBox, .{}, .{}), sizes.output + sizes.scratch);
    // An item of 45 members (the list of names grows to its fourth capacity) of 361 bytes, in a region of exactly that scratch.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"r\":{");
    for (0..45) |index| {
        if (index != 0) try input.append(allocator, ',');
        try input.print(allocator, "\"k{d:0>2}\":0", .{index});
    }
    try input.appendSlice(allocator, "}}");
    var region: [4096]u8 align(16) = undefined;
    @memcpy(region[0..input.items.len], input.items);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const decoded = try wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{});
    try std.testing.expectEqual(@as(usize, 0), decoded.used);
    try std.testing.expectEqual(@as(u32, @intCast(input.items.len - 6)), decoded.value.r.len);
    // The names are charged to the scratch, not to the output: too little scratch is OutOfMemory.
    try std.testing.expectError(error.OutOfMemory, wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], scratch[0..64], @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
    // The last name repeats the first, and is found with the same scratch.
    input.items[input.items.len - 7] = '0';
    input.items[input.items.len - 6] = '0';
    @memcpy(region[0..input.items.len], input.items);
    try std.testing.expectError(error.DuplicateField, wire.decodeInto(zerde.json, JsonRawBox, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.items.len], .{}, .{}));
}

// ---- a wide schema needs no help with the comptime branch quota --------------------------------------------------

const QuotaKey = struct { name: []const u8, ver: u32, tags: []const u16 };

const QuotaSpan = union(enum) {
    point: zerde.ByteString,
    range: struct {
        start: zerde.ByteString,
        end: ?zerde.ByteString,
        pub const serde = .{ .bytes = .string };
    },
    pub const serde = .{ .bytes = .string };
};

const QuotaGuard = struct {
    span: QuotaSpan,
    shard: [16]u8,
    generation: u64,
    key: QuotaKey,
    pub const serde = .{ .bytes = .string };
};

const QuotaRecord = struct {
    key: QuotaKey,
    payload: zerde.ByteString,
    meta: []const u8,
    guards: []const QuotaGuard,
    rev: ?u64,
    pub const serde = .{ .bytes = .string };
};

const QuotaEffect = union(enum) { put: QuotaRecord, delete: QuotaKey, touch: struct { key: QuotaKey, at: u64 } };

const QuotaResponse = union(enum) {
    v0: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v1: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v2: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v3: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v4: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v5: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v6: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v7: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v8: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v9: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v10: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    v11: struct { a: QuotaRecord, b: QuotaRecord, c: []const QuotaEffect, d: ?QuotaGuard, e: QuotaSpan },
    failed: struct { code: u16, message: []const u8, at: QuotaKey },
};

test "a wire type of a wide schema needs no comptime branch quota from the caller" {
    const W = wire.Wire(QuotaResponse);
    try std.testing.expect(@sizeOf(W) > 0);
    // The walk of both directions compiles and runs on it.
    const input = "{\"failed\":{\"code\":9,\"message\":\"no\",\"at\":{\"name\":\"k\",\"ver\":1,\"tags\":[1,2]}}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    const w = try wire.decode(zerde.json, QuotaResponse, &arena, region.base(), region.bytes[0..input.len], .{}, .{});
    try std.testing.expectEqual(@as(u8, 12), w.tag);
    try std.testing.expectEqual(@as(u16, 9), w.payload.failed.code);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try wire.encode(zerde.json, QuotaResponse, &arena, region.memory(), w, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 64 } });
    try std.testing.expectEqualStrings(input, out.written());
}

// ---- a literal's type is text -----------------------------------------------------------------------------------

const Tagged = struct {
    name: *const [3:0]u8,
    codes: []const *const [2:0]u8,

    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .codes = .{ .max_len = 2 } } };
};

test "a literal's type has the layout of a text, and every wire read and write takes it" {
    const value: Tagged = .{ .name = "abc", .codes = &.{ "de", "fg" } };
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const input = region.bytes[0..out.written().len];
    @memcpy(input, out.written());

    // Both texts stay in the input: the arena holds the list of their spans.
    const bound = comptime wire.maxArenaSize(zerde.cbor, Tagged, .{}, cfg);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..][0..bound]);
    const w = try wire.decode(zerde.cbor, Tagged, &arena, region.base(), input, .{}, cfg);
    try std.testing.expectEqualStrings("abc", try region.memory().bytesOf(w.name));

    // The rebuild makes each array with its sentinel, in an arena of exactly the bound.
    const rebuild_size = comptime wire.encodeArenaSize(zerde.cbor, Tagged, .{}, cfg);
    var scratch: [rebuild_size]u8 align(16) = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Tagged, &scratch_arena, region.memory(), w, &again.writer, .{}, .{ .deterministic = true }, cfg);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());

    var wrong = w;
    wrong.name.len = 2;
    var plain: std.heap.ArenaAllocator = .init(allocator);
    defer plain.deinit();
    try std.testing.expectError(error.LengthMismatch, wire.fromWire(Tagged, null, plain.allocator(), region.memory(), wrong));

    inline for (.{ false, true }) |stream| {
        const Decoder = if (stream) wire.StreamResumable(Tagged, .{}, cfg) else wire.Resumable(Tagged, .{}, cfg);
        const sizes = comptime if (stream) wire.streamRegionSizes(Tagged, .{}, cfg) else wire.resumableRegionSizes(Tagged, .{}, cfg);
        var output: [sizes.output]u8 align(16) = undefined;
        var decoder: Decoder = undefined;
        decoder.init(&output, @intFromPtr(&output));
        for (out.written(), 0..) |_, at| _ = try decoder.feed(out.written()[at..][0..1]);
        const decoded = try decoder.finish();
        try std.testing.expectEqual(@as(u32, 3), decoded.value.name.len);
        try std.testing.expectEqual(@as(u32, 2), decoded.value.codes.len);
    }
}

const Codes = struct {
    list: []const *const [2:0]u8,
    fixed: [3]*const [2:0]u8,
    either: union(enum) { code: *const [40:0]u8, none },
    checked: struct {
        code: *const [30:0]u8,

        pub const serde = .{ .deny_unknown_fields = true };

        pub fn check(self: @This()) !void {
            if (self.code[0] == 0) return error.InvalidValue;
        }
    },

    pub const serde = .{ .deny_unknown_fields = true };
};

test "the arena bounds count the arrays that a rebuild makes for literals" {
    const long = "0123456789012345678901234567890123456789";
    const value: Codes = .{ .list = &.{ "ab", "cd", "ef" }, .fixed = .{ "gh", "ij", "kl" }, .either = .{ .code = long }, .checked = .{ .code = "012345678901234567890123456789" } };
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64 } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const input = region.bytes[0..out.written().len];
    @memcpy(input, out.written());

    // A decode rebuilds the checked struct in the arena.
    const bound = comptime wire.maxArenaSize(zerde.cbor, Codes, .{}, cfg);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..][0..bound]);
    const w = try wire.decode(zerde.cbor, Codes, &arena, region.base(), input, .{}, cfg);

    const rebuild_size = comptime wire.encodeArenaSize(zerde.cbor, Codes, .{}, cfg);
    var scratch: [rebuild_size]u8 align(16) = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try wire.encode(zerde.cbor, Codes, &scratch_arena, region.memory(), w, &again.writer, .{}, .{ .deterministic = true }, cfg);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "a list of literals without a bound draws on the items for its spans and its arrays" {
    const Long = *const [40:0]u8;
    const Unbounded = struct { list: []const Long };
    // Each item: a slice of its list, which is a pointer, with the alignment slack of the list, and an array of 41.
    try std.testing.expectEqual(@as(usize, 4 * (@sizeOf(Long) + @alignOf(Long)) + 4 * 41), wire.encodeArenaSize(zerde.cbor, Unbounded, .{}, .{ .limits = .{ .max_items = 4 } }));
}

test "the sizes of literals, worked out by hand" {
    const Long = *const [200:0]u8;
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    // A rebuild makes three arrays of 41 bytes, and the larger of the union's two.
    const Arrays = struct { fixed: [3]*const [40:0]u8, either: union(enum) { short: *const [2:0]u8, long: *const [50:0]u8 } };
    try std.testing.expectEqual(@as(usize, 3 * 41 + 51), wire.encodeArenaSize(zerde.cbor, Arrays, .{}, cfg));
    // A decode rebuilds a checked struct in the arena, above the 256 bytes that every size has to spare.
    const Checked = struct {
        code: Long,

        pub const serde = .{ .deny_unknown_fields = true };

        pub fn check(_: @This()) !void {}
    };
    try std.testing.expectEqual(@as(usize, 201 + 256), wire.maxArenaSize(zerde.cbor, Checked, .{}, cfg));
    // A resumable read copies the text, whose length the type states, into the output.
    const Plain = struct {
        code: Long,

        pub const serde = .{ .deny_unknown_fields = true };
    };
    try std.testing.expectEqual(@as(usize, 200 + 256), wire.resumableRegionSizes(Plain, .{}, cfg).output);
}

const code: [200:0]u8 = @splat('c');
const codes: [10]*const [200:0]u8 = @splat(&code);

const Codebook = struct {
    codes: []const *const [200:0]u8 = &codes,
    n: u8,

    pub const serde = .{ .deny_unknown_fields = true };

    pub fn check(self: @This()) !void {
        if (self.codes.len == 0) return error.InvalidValue;
    }
};

test "the arena bound counts the arrays of the literals that a default holds" {
    // The check rebuilds the struct, the default with it, and the items of a default are none of the input's.
    const cfg = .{ .limits = .{ .max_items = 3 } };
    const input = "\xa1\x61n\x01";
    var region: Region = .{};
    @memcpy(region.bytes[0..input.len], input);
    const bound = comptime wire.maxArenaSize(zerde.cbor, Codebook, .{}, cfg);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..][0..bound]);
    const w = try wire.decode(zerde.cbor, Codebook, &arena, region.base(), region.bytes[0..input.len], .{}, cfg);
    try std.testing.expectEqual(@as(u32, 10), w.codes.len);
}
