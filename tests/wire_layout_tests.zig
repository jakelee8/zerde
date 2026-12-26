//! The wire layout in memory: defaults, padding, spans that alias, and the WebAssembly descriptors.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const check = support.check;
const wire = support.wire;

// ---- wire layout and WebAssembly: defaults, padding, spans that alias, empty descriptors ----------------------------

const wd_long: [4000]u8 = @splat('t');

const wd_name: [400]u8 = @splat('n');

const WdInner = struct { label: []const u8 = "in", nums: []const u16 = &.{ 7, 8 } };

const WdItem = struct {
    name: []const u8 = &wd_name,
    tags: []const []const u8 = &.{ "a", "bb" },
    inner: WdInner = .{ .label = "deep", .nums = &.{9} },
    blob: zerde.ByteString = .{ .bytes = "xyz" },
    pub const serde = .{ .bytes = .string };
};

const WdMsg = struct {
    title: []const u8 = &wd_long,
    ids: []const u32 = &.{ 1, 2, 3 },
    inners: [2]WdInner = @splat(.{}),
    extra: ?WdInner = .{},
    items: []const WdItem = &.{},
};

const wd_serde = .{ .deny_unknown_fields = true };

const wd_read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 20, .max_string_len = 16, .max_input_bytes = 64 } };

const wd_json_read = .{ .limits = .{ .max_items = 20, .max_string_len = 16, .max_input_bytes = 128 } };

const wd_expected: WdMsg = .{ .items = &@as([16]WdItem, @splat(.{})) };

const wd_cbor_input = "\xa1\x65items\x90" ++ @as([16]u8, @splat(0xa0));

const wd_json_input = "{\"items\":[{},{},{},{},{},{},{},{},{},{},{},{},{},{},{},{}]}";

/// The wire value of a defaults read holds `wd_expected` with every span inside the input or the output, and writes back.
fn expectWireDefaults(memory: zerde.wire.Memory, value: zerde.wire.Wire(WdMsg)) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualDeep(wd_expected, try zerde.wire.fromWire(WdMsg, null, arena, memory, value));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // `encode` counts the elements of the defaults, which the read's `max_items` does not.
    const encode_limits = .{ .limits = .{ .max_items = 256 } };
    const rebuild = try arena.alloc(u8, zerde.wire.encodeArenaSize(zerde.cbor, WdMsg, wd_serde, encode_limits));
    var rebuild_arena = std.heap.FixedBufferAllocator.init(rebuild);
    try zerde.wire.encode(zerde.cbor, WdMsg, &rebuild_arena, memory, value, &out.writer, wd_serde, .{}, encode_limits);
    const back = try zerde.cbor.parseSliceWith(WdMsg, arena, out.written(), wd_serde, .{});
    try std.testing.expectEqualDeep(wd_expected, back);
}

fn expectWireDefaultsIn(comptime Format: type, comptime read_cfg: anytype, input: []const u8) !void {
    var region: [64 * 1024]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    const base = @intFromPtr(&region);
    const sizes = comptime zerde.wire.regionSizes(Format, WdMsg, wd_serde, read_cfg);
    const output = region[1024..][0..sizes.output];
    var scratch: [sizes.scratch]u8 align(16) = undefined;
    const into = try zerde.wire.decodeInto(Format, WdMsg, output, &scratch, base, region[0..input.len], wd_serde, read_cfg);
    try expectWireDefaults(.{ .base = base, .regions = &.{ region[0..input.len], output } }, into.value);

    const bound = comptime zerde.wire.maxArenaSize(Format, WdMsg, wd_serde, read_cfg);
    var arena = std.heap.FixedBufferAllocator.init(region[1024..][0..bound]);
    const value = try zerde.wire.decode(Format, WdMsg, &arena, base, region[0..input.len], wd_serde, read_cfg);
    try expectWireDefaults(.{ .base = base, .regions = &.{ region[0..input.len], arena.buffer } }, value);
}

test "a declared default in a wire read is copied into the output, within regions of exactly the stated sizes" {
    try expectWireDefaultsIn(zerde.cbor, wd_read, wd_cbor_input);
    try expectWireDefaultsIn(zerde.json, wd_json_read, wd_json_input);

    var region: [64 * 1024]u8 align(16) = undefined;
    const sizes = comptime zerde.wire.resumableRegionSizes(WdMsg, wd_serde, wd_read);
    var decoder: zerde.wire.Resumable(WdMsg, wd_serde, wd_read) = undefined;
    decoder.init(region[0..sizes.output], @intFromPtr(&region));
    for (wd_cbor_input) |byte| _ = try decoder.feed(&.{byte});
    const decoded = try decoder.finish();
    try expectWireDefaults(.{ .base = @intFromPtr(&region), .regions = &.{region[0..sizes.output]} }, decoded.value);
}

const WdChecked = struct {
    rows: []const WdInner = &@as([20]WdInner, @splat(.{})),

    pub fn check(self: @This()) !void {
        if (self.rows.len != 20) return error.BadRows;
    }
};

const WdCheckedRows = struct {
    rows: []const WdDefaulted,

    pub fn check(self: @This()) !void {
        if (self.rows.len == 0) return error.BadRows;
    }
};

const WdDefaulted = struct { inners: []const WdInner = &@as([32]WdInner, @splat(.{})) };

test "the rebuild of a check has room for the lists of a default" {
    const cfg = .{ .limits = .{ .max_items = 4, .max_string_len = 16 }, .mode = zerde.cbor.Mode.strict };
    var region: [64 * 1024]u8 align(16) = undefined;
    region[0] = 0xa0;
    const sizes = comptime zerde.wire.regionSizes(zerde.cbor, WdChecked, wd_serde, cfg);
    const output = region[16..][0..sizes.output];
    const into = try zerde.wire.decodeInto(zerde.cbor, WdChecked, output, &.{}, @intFromPtr(&region), region[0..1], wd_serde, cfg);
    try std.testing.expectEqual(@as(u32, 20), into.value.rows.len);

    // The defaults of the elements of a list that draws on `max_items`.
    const input = "\xa1\x64rows\x8f" ++ @as([15]u8, @splat(0xa0));
    @memcpy(region[0..input.len], input);
    const row_cfg = .{ .limits = .{ .max_items = 18, .max_string_len = 16 }, .mode = zerde.cbor.Mode.strict };
    const row_sizes = comptime zerde.wire.regionSizes(zerde.cbor, WdCheckedRows, wd_serde, row_cfg);
    const rows = try zerde.wire.decodeInto(zerde.cbor, WdCheckedRows, region[64..][0..row_sizes.output], &.{}, @intFromPtr(&region), region[0..input.len], wd_serde, row_cfg);
    try std.testing.expectEqual(@as(u32, 15), rows.value.rows.len);
}

const WdPad = struct { a: u8, b: u32 };

const WdChoice = union(enum) { none, small: u8, big: u32 };

const WdHolder = struct { a: u8 = 1, o: ?u32 = null, u: WdChoice = .none, p: WdPad = .{ .a = 1, .b = 2 } };

const WdPads = struct { list: []const WdHolder, map: zerde.SortedMap(WdPad) };

/// The wire form with every byte that no member holds zero.
fn zeroedHolder(a: u8, o: ?u32, u: WdChoice, p: WdPad) zerde.wire.Wire(WdHolder) {
    var out: zerde.wire.Wire(WdHolder) = undefined;
    @memset(std.mem.asBytes(&out), 0);
    out.a = a;
    if (o) |present| {
        out.o.present = 1;
        out.o.value = present;
    }
    out.u.tag = @backingInt(std.meta.activeTag(u));
    if (u == .small) out.u.payload.small = u.small;
    out.p.a = p.a;
    out.p.b = p.b;
    return out;
}

fn expectZeroPadding(memory: zerde.wire.Memory, value: zerde.wire.Wire(WdPads)) !void {
    const Wire = zerde.wire.Wire;
    const list = try memory.listOf(Wire(WdHolder), value.list);
    const expected = [_]Wire(WdHolder){
        zeroedHolder(1, null, .none, .{ .a = 1, .b = 2 }),
        zeroedHolder(2, null, .none, .{ .a = 3, .b = 4 }),
        zeroedHolder(1, 5, .{ .small = 6 }, .{ .a = 1, .b = 2 }),
    };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), std.mem.sliceAsBytes(list));
    const entries = try memory.listOf(Wire(zerde.SortedMap(WdPad).Entry), value.map.entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0, 8, 0, 0, 0 }, std.mem.asBytes(&entries[0].value));
}

test "no padding of a wire read keeps what the region held" {
    const json_input =
        \\{"list":[{},{"a":2,"o":null,"u":"none","p":{"a":3,"b":4}},{"o":5,"u":{"small":6}}],"map":{"k":{"a":7,"b":8}}}
    ;
    var typed_arena = std.heap.ArenaAllocator.init(allocator);
    defer typed_arena.deinit();
    const value = try zerde.json.parseSliceWith(WdPads, typed_arena.allocator(), json_input, wd_serde, .{});
    var cbor_out = try writeCbor(value, wd_serde, .{ .deterministic = true });
    defer cbor_out.deinit();
    const wd_strict = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64, .max_string_len = 16 } };

    var region: [16 * 1024]u8 align(16) = undefined;
    const base = @intFromPtr(&region);
    const memory: zerde.wire.Memory = .{ .base = base, .regions = &.{&region} };
    inline for (.{ zerde.json, zerde.cbor }, .{ json_input, cbor_out.written() }) |Format, input| {
        @memset(&region, 0x53);
        @memcpy(region[0..input.len], input);
        var arena = std.heap.FixedBufferAllocator.init(region[1024..]);
        const read = if (Format == zerde.cbor) wd_strict else .{ .limits = .{ .max_items = 64, .max_string_len = 16 } };
        try expectZeroPadding(memory, try zerde.wire.decode(Format, WdPads, &arena, base, region[0..input.len], wd_serde, read));
    }

    @memset(&region, 0x53);
    var decoder: zerde.wire.Resumable(WdPads, wd_serde, wd_strict) = undefined;
    decoder.init(&region, base);
    _ = try decoder.feed(cbor_out.written());
    try expectZeroPadding(memory, (try decoder.finish()).value);
}

test "the root of a wire read keeps no padding" {
    const zero = @as([3]u8, @splat(0));
    var region: [1024]u8 align(16) = undefined;
    const input = "{\"a\":1,\"b\":2}";
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[64..]);
    const decoded = try zerde.wire.decode(zerde.json, WdPad, &arena, @intFromPtr(&region), region[0..input.len], .{}, .{});
    try std.testing.expectEqualSlices(u8, &zero, std.mem.asBytes(&decoded)[1..4]);

    const wd_strict = .{ .mode = zerde.cbor.Mode.strict };
    const serde = .{ .deny_unknown_fields = true };
    var decoder: zerde.wire.Resumable(WdPad, serde, wd_strict) = undefined;
    decoder.init(&region, @intFromPtr(&region));
    _ = try decoder.feed("\xa2\x61a\x01\x61b\x02");
    _ = try decoder.finish();
    // Where the value is read, before it is returned by value: all of it, before the first chunk.
    var region_arena = std.heap.FixedBufferAllocator.init(&region);
    const sink: zerde.wire.WireSink = .{ .base = 0, .memory = .{ .base = 0, .regions = &.{} }, .arena = &region_arena };
    const Reading = zerde.resumable.Reading(zerde.wire.WireSink, WdPad, serde, wd_strict, false);
    var reading: Reading = undefined;
    @memset(std.mem.asBytes(&reading), 0x53);
    reading = Reading.init(sink, region_arena.allocator());
    try std.testing.expectEqualSlices(u8, &@as([@sizeOf(zerde.wire.Wire(WdPad))]u8, @splat(0)), std.mem.asBytes(&reading.dest));
}

test "the wire sink and toWire zero every byte they do not set" {
    const Wire = zerde.wire.Wire;
    var region: [256]u8 align(16) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&region);
    const sink: zerde.wire.WireSink = .{ .base = @intFromPtr(&region), .memory = .{ .base = @intFromPtr(&region), .regions = &.{&region} }, .arena = &arena };
    const zero = @as([64]u8, @splat(0));
    const dirty = struct {
        fn make(comptime T: type) T {
            var out: T = undefined;
            @memset(std.mem.asBytes(&out), 0x53);
            return out;
        }
    };
    var some = dirty.make(Wire(?WdPad));
    _ = sink.someDest(?WdPad, &some, true);
    try std.testing.expectEqual(@as(u8, 1), some.present);
    some.present = 0;
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(?WdPad))], std.mem.asBytes(&some));
    var absent = dirty.make(Wire(?WdPad));
    try sink.none(?WdPad, &absent);
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(?WdPad))], std.mem.asBytes(&absent));
    var chosen = dirty.make(Wire(WdChoice));
    _ = sink.unionDest(WdChoice, "small", &chosen, true);
    try std.testing.expectEqual(@as(u8, 1), chosen.tag);
    chosen.tag = 0;
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(WdChoice))], std.mem.asBytes(&chosen));
    var bare = dirty.make(Wire(WdChoice));
    try sink.unionVoid(WdChoice, "none", &bare);
    try std.testing.expectEqualSlices(u8, zero[0..@sizeOf(Wire(WdChoice))], std.mem.asBytes(&bare));

    @memset(&region, 0x53);
    const items = try zerde.wire.toWire([]const WdPad, arena.allocator(), @intFromPtr(&region), &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } });
    const bytes = try sink.memory.resolve(items, 8, 4);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0 }, bytes);
}

const WdNode = struct { kids: []const WdNode };

test "fromWire with no read limits stops at 128 open containers, which a span that names itself would pass" {
    var region: [4096]u8 align(16) = undefined;
    const base = @intFromPtr(&region);
    const memory: zerde.wire.Memory = .{ .base = base, .regions = &.{&region} };
    const nodes: [*]zerde.wire.Wire(WdNode) = @ptrCast(&region);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 64 nodes and their lists are 128 containers, one node more is past it.
    for (0..65) |index| nodes[index] = .{ .kids = .{ .offset = @intCast((index + 1) * @sizeOf(zerde.wire.Wire(WdNode))), .len = 1 } };
    nodes[63].kids = .{ .offset = 0, .len = 0 };
    _ = try zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]);
    nodes[63].kids = .{ .offset = 64 * @sizeOf(zerde.wire.Wire(WdNode)), .len = 1 };
    nodes[64].kids = .{ .offset = 0, .len = 0 };
    try std.testing.expectError(error.WireNestingTooDeep, zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]));
    nodes[0].kids = .{ .offset = 0, .len = 1 };
    try std.testing.expectError(error.WireNestingTooDeep, zerde.wire.fromWire(WdNode, null, arena, memory, nodes[0]));
}

test "an empty descriptor with a null pointer is empty input to every wasm parse" {
    const Empty = struct {};
    const nothing: zerde.wasm.Slice = .{ .ptr = 0, .len = 0 };
    try std.testing.expectEqual(@as(usize, 0), (try zerde.wasm.bytesFromDescriptor(nothing)).len);
    const failed: zerde.wasm.Slice = .{ .ptr = 0, .len = 5 };
    try std.testing.expectError(error.NullPointer, zerde.wasm.bytesFromDescriptor(failed));
    try std.testing.expectError(error.NullPointer, zerde.wasm.parse(WdPad, allocator, failed));
    try std.testing.expectError(error.NullPointer, zerde.wasm.parseAliased(WdPad, allocator, failed));
    _ = try zerde.wasm.parse(Empty, allocator, nothing);
    _ = try zerde.wasm.parseAliased(Empty, allocator, nothing);
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.wasm.parse(WdPad, allocator, nothing));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.wasm.parseAliased(WdPad, allocator, nothing));
}

test "a wasm serialize that cannot allocate is OutOfMemory" {
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, zerde.wasm.serializeOwned(failing.allocator(), WdPad{ .a = 1, .b = 2 }));
}

const WdPadList = struct { rows: []const WdPad };

test "a resumable wire read allocates a list once, however large, so every item of it is zeroed" {
    const rows = try allocator.alloc(WdPad, 10_000);
    defer allocator.free(rows);
    @memset(rows, .{ .a = 1, .b = 2 });
    var out = try writeCbor(WdPadList{ .rows = rows }, .{}, .{ .deterministic = true });
    defer out.deinit();
    const cfg = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 50_003 } };
    const sizes = comptime zerde.wire.resumableRegionSizes(WdPadList, wd_serde, cfg);
    const output = try allocator.alignedAlloc(u8, .@"16", sizes.output);
    defer allocator.free(output);
    @memset(output, 0x53);
    var decoder: zerde.wire.Resumable(WdPadList, wd_serde, cfg) = undefined;
    decoder.init(output, @intFromPtr(output.ptr));
    _ = try decoder.feed(out.written());
    const value = (try decoder.finish()).value;
    const memory: zerde.wire.Memory = .{ .base = @intFromPtr(output.ptr), .regions = &.{output} };
    const items = try memory.listOf(zerde.wire.Wire(WdPad), value.rows);
    try std.testing.expectEqual(@as(usize, 10_000), items.len);
    for (items) |*item| try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 2, 0, 0, 0 }, std.mem.asBytes(item));
}
