//! `SortedMap`, for keys that are data.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const WireRecord = support.WireRecord;
const WireEffect = support.WireEffect;
const WireMsg = support.WireMsg;
const sampleMsg = support.sampleMsg;
const writeInWindows = support.writeInWindows;
const expectWindows = support.expectWindows;
const writeJson = support.writeJson;
const wire = support.wire;
const Region = support.Region;
const long_key = support.long_key;
const moving_allocator = support.moving_allocator;

// ---- a sorted map, for keys that are data ---------------------------------------------------------------------

const Labels = zerde.SortedMap([]const u8);

const Limits = zerde.SortedMap(u32);

const Maps = struct {
    id: u8,
    labels: Labels,
    limits: Limits,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .labels = .{ .max_len = 4 }, .limits = .{ .max_len = 3, .elem = .{ .max = 100 } } } };
};

fn sampleMaps() Maps {
    const labels = [_]Labels.Entry{ .{ .key = "a", .value = "x" }, .{ .key = "b", .value = "yy" }, .{ .key = "cc", .value = "" }, .{ .key = "ab", .value = "z" } };
    const limits = [_]Limits.Entry{ .{ .key = "r", .value = 5 }, .{ .key = "w", .value = 100 } };
    // The labels array above is not in order (`ab` after `cc`): the caller of a test sorts what it needs.
    return .{ .id = 1, .labels = .{ .entries = labels[0..3] }, .limits = .{ .entries = &limits } };
}

test "a sorted map is found by binary search, over every key of a set, and says when it is not sorted" {
    var storage: [40]Limits.Entry = undefined;
    var keys: [40][3]u8 = undefined;
    // Keys of one to three bytes, in encoded-key order: shorter first, then bytewise.
    var count: usize = 0;
    for (1..4) |length| {
        var letter: u8 = 'a';
        while (letter < 'a' + 13 and count < 40) : (letter += 1) {
            keys[count] = .{ letter, 'z', letter + 1 };
            storage[count] = .{ .key = keys[count][0..length], .value = @intCast(count) };
            count += 1;
        }
    }
    const map: Limits = .{ .entries = storage[0..count] };
    try std.testing.expect(map.isSorted());
    for (storage[0..count], 0..) |entry, at| {
        try std.testing.expectEqual(@as(?usize, at), map.index(entry.key));
        try std.testing.expectEqual(@as(?u32, @intCast(at)), map.get(entry.key));
        try std.testing.expectEqual(@as(u32, @intCast(at)), map.getPtr(entry.key).?.*);
    }
    // Keys that are not there, before, between and after.
    for ([_][]const u8{ "", "0", "aa", "b!", "zzzz", "q", "az!" }) |absent| try std.testing.expectEqual(@as(?u32, null), map.get(absent));
    // Edges: empty, one, two.
    const none: Limits = .{ .entries = &.{} };
    try std.testing.expectEqual(@as(?u32, null), none.get("a"));
    try std.testing.expect(none.isSorted());
    try std.testing.expectEqual(@as(?u32, 1), (Limits{ .entries = &.{.{ .key = "a", .value = 1 }} }).get("a"));
    // Not sorted, and a repeat.
    try std.testing.expect(!(Limits{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 1 } } }).isSorted());
    try std.testing.expect(!(Limits{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 1 } } }).isSorted());
    // Length first: `b` before `aa`.
    try std.testing.expect((Limits{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "aa", .value = 1 } } }).isSorted());
}

test "a sorted map is written in key order, in both formats, and read back; what is not in order is refused both ways" {
    const value = sampleMaps();
    var cbor_out = try writeCbor(value, .{}, .{ .deterministic = true });
    defer cbor_out.deinit();
    // {"id": 1, "labels": {"a": "x", "b": "yy", "cc": ""}, "limits": {"r": 5, "w": 100}} in deterministic order.
    try std.testing.expectEqualSlices(u8, &.{
        0xa3, 0x62, 'i',  'd',  0x01,
        0x66, 'l',  'a',  'b',  'e',
        'l',  's',  0xa3, 0x61, 'a',
        0x61, 'x',  0x61, 'b',  0x62,
        'y',  'y',  0x62, 'c',  'c',
        0x60, 0x66, 'l',  'i',  'm',
        'i',  't',  's',  0xa2, 0x61,
        'r',  0x05, 0x61, 'w',  0x18,
        0x64,
    }, cbor_out.written());
    const back = try zerde.cbor.parseSliceWith(Maps, allocator, cbor_out.written(), .{}, strict);
    defer zerde.free(allocator, back);
    try std.testing.expectEqualStrings("yy", back.labels.get("b").?);
    try std.testing.expectEqual(@as(?u32, 100), back.limits.get("w"));
    try std.testing.expect(back.labels.isSorted());
    var json_out = try writeJson(value, .{}, .{});
    defer json_out.deinit();
    try std.testing.expectEqualStrings("{\"id\":1,\"labels\":{\"a\":\"x\",\"b\":\"yy\",\"cc\":\"\"},\"limits\":{\"r\":5,\"w\":100}}", json_out.written());
    const from_json = try zerde.json.parseSlice(Maps, allocator, json_out.written());
    defer zerde.free(allocator, from_json);
    try std.testing.expectEqualStrings("x", from_json.labels.get("a").?);
    // The default CBOR write, with indefinite maps, reads back too.
    var plain = try writeCbor(value, .{}, .{});
    defer plain.deinit();
    const again = try zerde.cbor.parseSlice(Maps, allocator, plain.written());
    defer zerde.free(allocator, again);
    try std.testing.expectEqual(@as(usize, 3), again.labels.entries.len);

    // A write refuses entries out of order, and a repeat, in every format, with the errors of a strict read.
    const unordered: Limits = .{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 2 } } };
    const repeated: Limits = .{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } } };
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &sink.writer, unordered, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.json, &sink.writer, unordered, .{}, .{}));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &sink.writer, repeated, .{}, .{}));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &sink.writer, repeated, .{}, .{}));
}

test "a sorted map read refuses a repeated key in every read, and an unsorted one only when strict; any other read sorts it" {
    const E = error.NonDeterministicEncoding;
    const D = error.DuplicateField;
    // CBOR, lenient and strict: {"limits": ...} is the field, with the keys of the map in the order given.
    const prefix = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xa0, 0x66, 'l', 'i', 'm', 'i', 't', 's' };
    const unsorted = prefix ++ [_]u8{ 0xa2, 0x61, 'w', 0x01, 0x61, 'r', 0x02 };
    const repeat = prefix ++ [_]u8{ 0xa2, 0x61, 'r', 0x01, 0x61, 'r', 0x02 };
    const long_first = prefix ++ [_]u8{ 0xa2, 0x62, 'a', 'a', 0x01, 0x61, 'b', 0x02 };
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(Maps, allocator, &unsorted, .{}, strict));
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(Maps, allocator, &long_first, .{}, strict));
    inline for (.{ zerde.cbor.Mode.lenient, zerde.cbor.Mode.strict }) |mode| {
        try std.testing.expectError(D, zerde.cbor.parseSliceWith(Maps, allocator, &repeat, .{}, zerde.cbor.ReadConfig{ .mode = mode }));
    }
    const lenient = try zerde.cbor.parseSlice(Maps, allocator, &long_first);
    defer zerde.free(allocator, lenient);
    try std.testing.expect(lenient.limits.isSorted());
    try std.testing.expectEqualStrings("b", lenient.limits.entries[0].key);
    try std.testing.expectEqual(@as(?u32, 1), lenient.limits.get("aa"));
    const swapped = try zerde.cbor.parseSlice(Maps, allocator, &unsorted);
    defer zerde.free(allocator, swapped);
    try std.testing.expectEqual(@as(?u32, 2), swapped.limits.get("r"));
    try std.testing.expectEqual(@as(?u32, 1), swapped.limits.get("w"));

    // JSON has no mode and keeps no order: the entries are sorted, and a repeat anywhere in the map is refused.
    const ByKey = zerde.SortedMap(u8);
    const by_length = try zerde.json.parseSlice(ByKey, allocator, "{\"aa\":1,\"b\":2}");
    defer zerde.free(allocator, by_length);
    try std.testing.expectEqualStrings("b", by_length.entries[0].key);
    try std.testing.expectEqualStrings("aa", by_length.entries[1].key);
    try std.testing.expectEqual(@as(?u8, 1), by_length.get("aa"));
    try std.testing.expectError(D, zerde.json.parseSlice(ByKey, allocator, "{\"aa\":1,\"b\":2,\"aa\":3}"));
    try std.testing.expectError(D, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"a\":\"y\"},\"limits\":{}}"));
    // `\u0061` is `a`: a repeat of it, and an order that only holds for the spelling.
    try std.testing.expectError(D, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"\\u0061\":\"y\"},\"limits\":{}}"));
    const spelled = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"\\u0061\":\"x\",\"b\\n\":\"y\"},\"limits\":{}}");
    defer zerde.free(allocator, spelled);
    try std.testing.expectEqualStrings("y", spelled.labels.get("b\n").?);
    const escaped = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\",\"\\u0063\\u0063\":\"y\",\"\\u0062\":\"z\"},\"limits\":{}}");
    defer zerde.free(allocator, escaped);
    try std.testing.expect(escaped.labels.isSorted());
    try std.testing.expectEqualStrings("y", escaped.labels.get("cc").?);
    // The same with the values failing after keys were read: nothing is left allocated (the testing allocator checks).
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{\"a\":\"x\"},\"limits\":{\"\\u0061\":5,\"b\":101}}"));

    // A decode into the wire layout sorts the entries too, keys resolved through the memory.
    const text = "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"a\":\"z\"}}";
    var region: Region = .{};
    @memcpy(region.bytes[0..text.len], text);
    const cfg = .{ .limits = .{ .max_items = 64, .max_string_len = 16, .max_input_bytes = 4096 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, LabelsOnly, .{}, cfg).total();
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[text.len..][0..bound]);
    const w = try support.decodeArena(zerde.json, LabelsOnly, &arena, region.base(), region.bytes[0..text.len], .{}, cfg);
    const mem = region.memory();
    const entries = try mem.listOf(wire.Wire(Labels.Entry), w.labels.entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    for (entries, [_][]const u8{ "a", "b", "cc" }, [_][]const u8{ "z", "y", "x" }) |entry, key, value| {
        try std.testing.expectEqualStrings(key, try mem.bytesOf(entry.key));
        try std.testing.expectEqualStrings(value, try mem.bytesOf(entry.value));
    }
}

/// A JSON read of an unsorted sorted map, `DuplicateField` taken as the result it should be when `repeats`.
fn parseUnsortedLabels(failing: std.mem.Allocator, input: []const u8, repeats: bool) !void {
    const value = zerde.json.parseSlice(LabelsOnly, failing, input) catch |err| {
        if (repeats and err == error.DuplicateField) return;
        return err;
    };
    zerde.free(failing, value);
    if (repeats) return error.TestUnexpectedResult;
}

test "an unsorted sorted map read frees what it read, on a repeat and on every failed allocation" {
    try std.testing.checkAllAllocationFailures(moving_allocator, parseUnsortedLabels, .{ "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"a\":\"z\"}}", false });
    try std.testing.checkAllAllocationFailures(moving_allocator, parseUnsortedLabels, .{ "{\"labels\":{\"cc\":\"x\",\"\\u0062\":\"y\",\"\\u0063c\":\"z\"}}", true });
}

test "a sorted map's bounds are checked before it is allocated, and its values have their own" {
    // Five labels where four are the most: refused from the map's head, with nothing allocated.
    var counting = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const five = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xa5, 0x61, 'a', 0x60, 0x61, 'b', 0x60, 0x61, 'c', 0x60, 0x61, 'd', 0x60, 0x61, 'e', 0x60, 0x66, 'l', 'i', 'm', 'i', 't', 's', 0xa0 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSliceAliasedWith(Maps, counting.allocator(), &five, .{}, strict));
    // An indefinite map is bounded as it is read.
    const indefinite = [_]u8{ 0xbf, 0x62, 'i', 'd', 0x01, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x61, 'a', 0x60, 0x61, 'b', 0x60, 0x61, 'c', 0x60, 0x61, 'd', 0x60, 0x61, 'e', 0x60, 0xff, 0x66, 'l', 'i', 'm', 'i', 't', 's', 0xa0, 0xff };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Maps, allocator, &indefinite));
    // The limits map allows three entries of at most 100.
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":101}}"));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":1,\"b\":2,\"c\":3,\"d\":4}}"));
    const ok = try zerde.json.parseSlice(Maps, allocator, "{\"id\":1,\"labels\":{},\"limits\":{\"a\":1,\"b\":2,\"c\":100}}");
    defer zerde.free(allocator, ok);
    try std.testing.expectEqual(@as(?u32, 100), ok.limits.get("c"));
}

test "a sorted map of more entries than max_len is refused at the first one over, before more is allocated" {
    // 200 sorted keys against max_len 3: an allocator that fails at the 50th allocation is never reached.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "{\"id\":1,\"labels\":{},\"limits\":{");
    for (0..200) |at| {
        if (at != 0) try text.append(allocator, ',');
        try text.print(allocator, "\"k{d:0>3}\":1", .{at});
    }
    try text.appendSlice(allocator, "}}");
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 50 });
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Maps, failing.allocator(), text.items));
    try std.testing.expect(failing.allocations <= 20);
    // The same through a decode into regions, which has nothing to grow into.
    var region: Region = .{};
    @memcpy(region.bytes[0..text.items.len], text.items);
    const cfg = .{ .limits = .{ .max_items = 512, .max_string_len = 16, .max_input_bytes = 4096 } };
    const sizes = comptime wire.sizes(.{ .whole = zerde.json }, Maps, .{}, cfg);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    try std.testing.expectError(error.LengthOutOfBounds, wire.decode(zerde.json, Maps, region.bytes[8192..][0..sizes.output], &scratch, region.base(), region.bytes[0..text.items.len], .{}, cfg));
}

const LabelsOnly = struct {
    labels: Labels,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .labels = .{ .max_len = 4 } } };
};

test "a lenient CBOR sorted map decodes within exactly its sizes: its keys are not recorded for a repeat check" {
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.lenient, .limits = .{ .max_input_bytes = 256, .max_items = 64, .max_string_len = 16 } };
    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, LabelsOnly, .{}, cfg);
    // Indefinite maps with definite keys, and with chunked keys; the bound must hold for both.
    const plain = [_]u8{ 0xbf, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x61, 'a', 0x61, 'x', 0x61, 'b', 0x61, 'x', 0x61, 'c', 0x61, 'x', 0x61, 'd', 0x61, 'x', 0xff, 0xff };
    const chunked = [_]u8{ 0xbf, 0x66, 'l', 'a', 'b', 'e', 'l', 's', 0xbf, 0x7f, 0x61, 'a', 0xff, 0x61, 'x', 0x7f, 0x61, 'b', 0xff, 0x61, 'x', 0x7f, 0x61, 'c', 0xff, 0x61, 'x', 0x7f, 0x61, 'd', 0xff, 0x61, 'x', 0xff, 0xff };
    inline for (.{ &plain, &chunked }) |input| {
        var region: [2048]u8 align(16) = undefined;
        @memcpy(region[0..input.len], input);
        var scratch: [sizes.scratch]u8 align(16) = undefined;
        const decoded = try wire.decode(zerde.cbor, LabelsOnly, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..input.len], .{}, cfg);
        try std.testing.expectEqual(@as(u32, 4), decoded.value.labels.entries.len);
    }
    // A repeat and a disorder are still refused, by the order of the keys.
    var repeat = plain;
    repeat[14] = 'a';
    var region: [2048]u8 align(16) = undefined;
    @memcpy(region[0..repeat.len], &repeat);
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    try std.testing.expectError(error.DuplicateField, wire.decode(zerde.cbor, LabelsOnly, region[1024..][0..sizes.output], &scratch, @intFromPtr(&region), region[0..repeat.len], .{}, cfg));
}

test "a sorted map decodes into the wire layout with its keys in the input, and its arena bound holds" {
    var out = try writeCbor(sampleMaps(), .{}, .{ .deterministic = true });
    defer out.deinit();
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64, .max_string_len = 64, .max_input_bytes = 4096 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Maps, .{}, cfg).total();
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..][0..bound]);
    const w = try support.decodeArena(zerde.cbor, Maps, &arena, region.base(), region.bytes[0..len], .{}, cfg);
    const mem = region.memory();
    const entries = try mem.listOf(wire.Wire(Labels.Entry), w.labels.entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    // A key is a span of the input and a value is its own layout: nothing was copied but the array of entries.
    const key = try mem.bytesOf(entries[1].key);
    try std.testing.expectEqualStrings("b", key);
    try std.testing.expect(@intFromPtr(key.ptr) >= region.base() and @intFromPtr(key.ptr) < region.base() + len);
    try std.testing.expectEqualStrings("yy", try mem.bytesOf(entries[1].value));
    try std.testing.expect(arena.end_index <= bound);
    // And back to the bytes it came from.
    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    var scratch: [1024]u8 = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    try wire.encode(zerde.cbor, Maps, &scratch_arena, mem, w, &again.writer, .{}, .{ .deterministic = true }, cfg);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "a wire value from outside is not trusted: spans outside the memory or misaligned are refused" {
    var region: Region = .{};
    var other: [64]u8 align(16) = undefined;
    const mem = region.memory();
    var arena_buffer: [1024]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&arena_buffer);
    const Effect = wire.Wire(WireEffect);
    const Holder = struct { xs: []const u32, names: []const []const u8 };
    const HolderWire = wire.Wire(Holder);
    // Inside the region, aligned: fine.
    @memcpy(region.bytes[0..4], &[4]u8{ 1, 0, 0, 0 });
    var w = std.mem.zeroes(HolderWire);
    w.xs = .{ .offset = 0, .len = 1 };
    try std.testing.expectEqualSlices(u32, &.{1}, (try wire.fromWire(Holder, null, arena.allocator(), mem, w)).xs);
    // Past the end, before the start, misaligned, and a sum that overflows.
    w.xs = .{ .offset = region.bytes.len - 2, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    w.xs = .{ .offset = 2, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    w.xs = .{ .offset = std.math.maxInt(u32), .len = std.math.maxInt(u32) };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    const low_mem: wire.Memory = .{ .base = mem.base -% 1, .regions = mem.regions };
    w.xs = .{ .offset = 0, .len = 1 };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), low_mem, w));
    // Before the start of the region is refused for bytes too, which have no alignment to refuse it.
    try std.testing.expectError(error.OffsetOutOfRange, low_mem.bytesOf(.{ .offset = 0, .len = 1 }));
    try std.testing.expectEqual(@as(usize, 1), (try mem.bytesOf(.{ .offset = 0, .len = 1 })).len);
    // Memory the caller did not name is refused even when it is real.
    const outside: wire.Memory = .{ .base = @intFromPtr(&other), .regions = mem.regions };
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), outside, w));
    // A text span is checked the same way, and so is the span of an inner list.
    var names = std.mem.zeroes(Effect);
    _ = &names;
    w.xs = .{ .offset = 0, .len = 0 };
    w.names = .{ .offset = 4, .len = 1 };
    @memset(region.bytes[4..12], 0);
    try std.testing.expectEqual(@as(usize, 0), (try wire.fromWire(Holder, null, arena.allocator(), mem, w)).names[0].len);
    @memset(region.bytes[4..12], 0xff);
    try std.testing.expectError(error.OffsetOutOfRange, wire.fromWire(Holder, null, arena.allocator(), mem, w));
    // A tag that names nothing, an enum value and a presence byte that mean nothing.
    var bad = std.mem.zeroes(Effect);
    bad.tag = 9;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(WireEffect, null, arena.allocator(), mem, bad));
    var level = std.mem.zeroes(wire.Wire(WireRecord));
    level.level = 99;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(WireRecord, null, arena.allocator(), mem, level));
    var presence = std.mem.zeroes(wire.Wire(?u32));
    presence.present = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(?u32, null, arena.allocator(), mem, presence));
    presence.present = 1;
    presence.value = 5;
    try std.testing.expectEqual(@as(?u32, 5), try wire.fromWire(?u32, null, arena.allocator(), mem, presence));
    // A zero length is no memory: it needs no region and makes no pointer.
    const none: wire.Memory = .{ .base = 0, .regions = &.{} };
    try std.testing.expectEqual(@as(usize, 0), (try none.bytesOf(.{ .offset = 0, .len = 0 })).len);
    // spanOf, the inverse of resolve: a region must hold the bytes, after the base and within 32 bits of it.
    const text = "hello";
    const here: wire.Memory = .{ .base = @intFromPtr(text), .regions = &.{text} };
    const span = try here.spanOf(text[1..4]);
    try std.testing.expectEqual(@as(u32, 1), span.offset);
    try std.testing.expectEqualStrings("ell", try here.bytesOf(span));
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 0 }, try here.spanOf(&.{}));
    const far: wire.Memory = .{ .base = @intFromPtr(text) -% 0xffff_fffe, .regions = &.{text} };
    try std.testing.expectError(error.OffsetOutOfRange, far.spanOf(text[0..5]));
    const past: wire.Memory = .{ .base = @intFromPtr(text) + 1, .regions = &.{text} };
    try std.testing.expectError(error.OffsetOutOfRange, past.spanOf(text));
    // Bytes that no region holds whole: beside it, and half in it.
    const part: wire.Memory = .{ .base = @intFromPtr(text), .regions = &.{text[0..3]} };
    try std.testing.expectError(error.OffsetOutOfRange, part.spanOf(text[3..5]));
    try std.testing.expectError(error.OffsetOutOfRange, part.spanOf(text[2..4]));
    const upper: wire.Memory = .{ .base = @intFromPtr(text), .regions = &.{text[2..]} };
    try std.testing.expectError(error.OffsetOutOfRange, upper.spanOf(text[1..3]));
}

test "the rules of the schema apply to a wire decode, and an offset that does not fit is an error" {
    const msg = sampleMsg();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, msg, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    const cfg = .{ .limits = .{ .max_string_len = 64, .max_items = 256 } };
    // A field bound refuses: five effects, at most four.
    var five: std.ArrayList(WireEffect) = .empty;
    defer five.deinit(allocator);
    for (0..5) |_| try five.append(allocator, .noop);
    var big = msg;
    big.effects = five.items;
    var big_out: std.Io.Writer.Allocating = .init(allocator);
    defer big_out.deinit();
    try zerde.serializeWith(zerde.cbor, &big_out.writer, big, .{}, .{ .deterministic = true });
    @memcpy(region.bytes[0..big_out.written().len], big_out.written());
    try std.testing.expectError(error.LengthOutOfBounds, support.decodeArena(zerde.cbor, WireMsg, &arena, region.base(), region.bytes[0..big_out.written().len], .{}, cfg));

    // Strict mode refuses a non-deterministic input.
    var lenient = std.ArrayList(u8).empty;
    defer lenient.deinit(allocator);
    try lenient.append(allocator, 0xbf);
    try lenient.appendSlice(allocator, out.written()[1..]);
    try lenient.append(allocator, 0xff);
    @memcpy(region.bytes[0..lenient.items.len], lenient.items);
    arena.reset();
    try std.testing.expectError(error.NonDeterministicEncoding, support.decodeArena(zerde.cbor, WireMsg, &arena, region.base(), region.bytes[0..lenient.items.len], .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 256 } }));

    // The base: before the input is an error, and so is an offset beyond 32 bits (a native base of 0).
    @memcpy(region.bytes[0..len], out.written());
    arena.reset();
    try std.testing.expectError(error.OffsetOutOfRange, support.decodeArena(zerde.cbor, WireMsg, &arena, region.base() + region.bytes.len, region.bytes[0..len], .{}, cfg));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    if (@sizeOf(usize) > 4) try std.testing.expectError(error.OffsetOutOfRange, support.decodeArena(zerde.cbor, WireMsg, &arena, 0, region.bytes[0..len], .{}, cfg));
    // Bytes after the message are not part of it.
    var trailing: [1024]u8 = undefined;
    @memcpy(trailing[0..len], out.written());
    trailing[len] = 0;
    try std.testing.expectError(error.TrailingCharacters, support.decodeArena(zerde.cbor, WireMsg, &arena, region.base(), trailing[0 .. len + 1], .{}, cfg));
}

test "a wire type read through the typed layer: Hooked, wire_memory and readTyped" {
    const Holder = struct {
        id: u8,
        effect: wire.Hooked(WireEffect),
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const effect = sampleMsg().effects[0];
    var enc: std.Io.Writer.Allocating = .init(allocator);
    defer enc.deinit();
    try zerde.serializeWith(zerde.cbor, &enc.writer, effect, .{}, .{ .deterministic = true });
    try out.writer.writeAll(&.{ 0xa2, 0x62, 'i', 'd', 0x03, 0x66, 'e', 'f', 'f', 'e', 'c', 't' });
    try out.writer.writeAll(enc.written());
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var fixed = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    var d = try zerde.cbor.sliceDeserializer(fixed.allocator(), region.bytes[0..len], .{});
    defer d.deinit(fixed.allocator());
    d.can_borrow_strings = true;
    const memory = region.memory();
    d.wire_memory = &memory;
    const holder = try zerde.typed.deserialize(Holder, fixed.allocator(), &d, .{});
    try d.finish();
    try std.testing.expectEqual(@as(u8, 3), holder.id);
    try std.testing.expectEqual(@as(u8, 0), holder.effect.value.tag);
    try std.testing.expectEqualStrings("k1", try region.memory().bytesOf(holder.effect.value.payload.put.key));
    // Without a memory there is no place for the value.
    var plain = try zerde.cbor.sliceDeserializer(fixed.allocator(), region.bytes[0..len], .{});
    defer plain.deinit(fixed.allocator());
    plain.can_borrow_strings = true;
    try std.testing.expectError(error.OffsetOutOfRange, zerde.typed.deserialize(Holder, fixed.allocator(), &plain, .{}));
    // A call site's config for the inner type: HookedWith.
    const Renamed = struct { first_name: []const u8 };
    const Named = struct { person: wire.HookedWith(Renamed, .{ .rename_all = zerde.FieldCase.camelCase }) };
    var named_region: Region = .{};
    const named_input = "{\"person\":{\"firstName\":\"Ada\"}}";
    @memcpy(named_region.bytes[0..named_input.len], named_input);
    var named_arena = std.heap.FixedBufferAllocator.init(named_region.bytes[named_input.len..]);
    var named_d = try zerde.json.sliceDeserializer(named_arena.allocator(), named_region.bytes[0..named_input.len], .{});
    defer named_d.deinit(named_arena.allocator());
    named_d.can_borrow_strings = true;
    const named_memory = named_region.memory();
    named_d.wire_memory = &named_memory;
    const named = try zerde.typed.deserialize(Named, named_arena.allocator(), &named_d, .{});
    try std.testing.expectEqualStrings("Ada", try named_region.memory().bytesOf(named.person.value.first_name));
    // readTyped only before the first event.
    var pull = try zerde.cbor.pullReader(allocator, enc.written(), .{});
    defer pull.deinit();
    _ = try pull.next();
    try std.testing.expectError(error.InvalidCborState, pull.readTyped(WireEffect, allocator, .{}));
    // The item is taken: the reader is done after it, in both formats.
    var taken = try zerde.cbor.pullReader(allocator, enc.written(), .{});
    defer taken.deinit();
    const typed_effect = try taken.readTyped(WireEffect, allocator, .{});
    defer zerde.free(allocator, typed_effect);
    try std.testing.expect((try taken.next()) == null);
    try std.testing.expectError(error.InvalidCborState, taken.readTyped(WireEffect, allocator, .{}));
    try taken.finish();
    var json_pull = try zerde.json.pullReader(allocator, "\"noop\"", .{});
    defer json_pull.deinit();
    _ = try json_pull.readTyped(WireEffect, allocator, .{});
    try std.testing.expect((try json_pull.next()) == null);
    try std.testing.expectError(error.InvalidJsonState, json_pull.readTyped(WireEffect, allocator, .{}));
    var json_started = try zerde.json.pullReader(allocator, "[1]", .{});
    defer json_started.deinit();
    _ = try json_started.next();
    try std.testing.expectError(error.InvalidJsonState, json_started.readTyped(WireEffect, allocator, .{}));
}

test "integer keys, a Raw and bounds in a wire type, and their keys in the description" {
    const Frame = struct {
        id: u16,
        meta: zerde.cbor.Raw,
        tags: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .id = .{ .key = 0 }, .meta = .{ .key = 1, .max_len = 32 }, .tags = .{ .key = 2, .max_len = 3 } } };
    };
    const node = comptime wire.describe(Frame, .{});
    try std.testing.expectEqual(@as(i128, 2), @as(i128, node.members[2].wire.integer));
    try std.testing.expectEqual(zerde.reflect.Kind.raw, node.members[1].node.kind);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, Frame{ .id = 7, .meta = .{ .bytes = &.{ 0xa1, 0x61, 'k', 0x01 } }, .tags = "ab" }, .{}, .{ .deterministic = true });
    var region: Region = .{};
    const len = out.written().len;
    @memcpy(region.bytes[0..len], out.written());
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[len..]);
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 32 } };
    const w = try support.decodeArena(zerde.cbor, Frame, &arena, region.base(), region.bytes[0..len], .{}, cfg);
    try std.testing.expectEqual(@as(u16, 7), w.id);
    const meta_bytes = try region.memory().bytesOf(w.meta);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'k', 0x01 }, meta_bytes);
    // The raw span is the very bytes of the input: no copy, and the arena holds nothing for it.
    try std.testing.expect(@intFromPtr(meta_bytes.ptr) >= region.base() and @intFromPtr(meta_bytes.ptr) < region.base() + len);
    // A span must be reachable from the base, so the refused input lies in a region too (the field that is too
    // long is read after `meta`, whose span is made as it is read).
    const refused = [_]u8{ 0xa3, 0x00, 0x01, 0x01, 0xa0, 0x02, 0x64, 'a', 'b', 'c', 'd' };
    var bad: Region = .{};
    @memcpy(bad.bytes[0..refused.len], &refused);
    var bad_arena = std.heap.FixedBufferAllocator.init(bad.bytes[refused.len..]);
    try std.testing.expectError(error.LengthOutOfBounds, support.decodeArena(zerde.cbor, Frame, &bad_arena, bad.base(), bad.bytes[0..refused.len], .{}, cfg));
    try std.testing.expect(wire.sizes(.{ .whole = zerde.cbor }, Frame, .{}, cfg).total() > 0);
}

// ---- a sorted map in the resumable write -----------------------------------------------------------------------

const inner_entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "x", .value = 1 }, .{ .key = "yy", .value = 255 } };

const window_entries = [_]zerde.SortedMap(zerde.SortedMap(u8)).Entry{
    .{ .key = "a", .value = .{ .entries = &inner_entries } },
    .{ .key = "bb", .value = .{ .entries = &.{} } },
    .{ .key = "q\"\\\n", .value = .{ .entries = &inner_entries } },
    .{ .key = "\xc3\xa9\xe2\x82\xac", .value = .{ .entries = &inner_entries } },
    .{ .key = long_key, .value = .{ .entries = &inner_entries } },
};

const WindowedMap = struct {
    head: u8,
    m: zerde.SortedMap(zerde.SortedMap(u8)),
    tail: []const u8,
    pub const serde = .{ .fields = .{ .m = .{ .max_len = 8 } } };
};

test "a sorted map is written in windows as it is written whole, in JSON and CBOR, a key longer than the window included" {
    const value: WindowedMap = .{ .head = 7, .m = .{ .entries = &window_entries }, .tail = "after the map" };
    try expectWindows(zerde.json, WindowedMap, value, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, value, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, value, .{}, .{ .deterministic = true });
    const empty: WindowedMap = .{ .head = 0, .m = .{ .entries = &.{} }, .tail = "" };
    try expectWindows(zerde.json, WindowedMap, empty, .{}, .{});
    try expectWindows(zerde.cbor, WindowedMap, empty, .{}, .{ .deterministic = true });
    // A window of one token's room: a key goes through it a few bytes at a time.
    const got = try writeInWindows(zerde.json, WindowedMap, value, .{}, .{}, zerde.resumable.Writer(zerde.json, WindowedMap, .{}, .{}).min_window);
    defer allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"" ++ long_key ++ "\":{\"x\":1,\"yy\":255}") != null);
}

test "a resumable write of a sorted map refuses entries that are not in order, as the whole write does, before the entry" {
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "c", .value = 2 }, .{ .key = "b", .value = 3 } };
    const repeated = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } };
    const Holder = struct { m: zerde.SortedMap(u8) };
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        inline for (.{ .{ &entries, error.NonDeterministicEncoding }, .{ &repeated, error.DuplicateField } }) |case| {
            const value: Holder = .{ .m = .{ .entries = case[0] } };
            var resumed = zerde.resumable.Writer(Format, Holder, .{}, .{}).init();
            var window: [128]u8 = undefined;
            var written: std.ArrayList(u8) = .empty;
            defer written.deinit(allocator);
            while (true) {
                const filled = resumed.fill(value, &window) catch |err| {
                    try std.testing.expectEqual(case[1], err);
                    break;
                };
                try written.appendSlice(allocator, window[0..filled.len]);
                try std.testing.expect(!filled.done);
            }
        }
    }
}

test "a sorted map is a kind of its own, described as a span of its pairs" {
    const Held = struct { m: zerde.SortedMap(u32) };
    try std.testing.expectEqual(zerde.reflect.Kind.sorted_map, zerde.reflect.kindOf(zerde.SortedMap(u32)));
    const node = comptime wire.describe(Held, .{});
    const map = node.members[0].node;
    try std.testing.expectEqual(zerde.reflect.Kind.sorted_map, map.kind);
    try std.testing.expectEqual(@sizeOf(wire.Span), map.size);
    const pair = map.element.?;
    try std.testing.expectEqual(zerde.reflect.Kind.@"struct", pair.kind);
    try std.testing.expectEqualStrings("key", pair.members[0].name);
    try std.testing.expectEqualStrings("value", pair.members[1].name);
    try std.testing.expectEqual(zerde.reflect.Kind.int, pair.members[1].node.kind);
}
