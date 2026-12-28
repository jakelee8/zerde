//! Memory follows the data that arrived.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const wire = support.wire;
const moving_allocator = support.moving_allocator;

// ---- Memory follows the data that arrived ------------------------------------------------------------------------------------

/// An allocator that notes the largest single request.
const PeakAllocator = struct {
    child: std.mem.Allocator,
    largest: usize = 0,

    fn init(child: std.mem.Allocator) PeakAllocator {
        return .{ .child = child };
    }

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Notes a request and says whether to serve it: a request beyond any test's need is refused, not made.
    fn note(self: *PeakAllocator, len: usize) bool {
        self.largest = @max(self.largest, len);
        return len <= 64 * 1024 * 1024;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return if (self.note(len)) self.child.rawAlloc(len, alignment, ra) else null;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return self.note(len) and self.child.rawResize(memory, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        return if (self.note(len)) self.child.rawRemap(memory, alignment, len, ra) else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

fn nestedList(comptime depth: usize) type {
    return if (depth == 0) struct { a: [8]u64 } else []const nestedList(depth - 1);
}

test "a head that claims more items than the input holds takes no memory for them" {
    const Big = struct { a: [8]u64 };
    const most = 1024 * 1024;
    // The head is refused, before the item that has the wrong type.
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.cbor, []const bool, allocator, "\x85\x01"));
    {
        var peak: PeakAllocator = .init(allocator);
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.msgpack, []const Big, peak.allocator(), "\xdd\xff\xff\xff\xff"));
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.value.parseSlice(zerde.msgpack, peak.allocator(), "\xdf\xff\xff\xff\xff\xa1a\x00"));
        // Refused at the head, before the first item has any room.
        try std.testing.expectEqual(@as(usize, 0), peak.largest);
        // Items that the input has a byte for each, and no more.
        var claim: [65536]u8 = @splat(0x00);
        claim[0..5].* = .{ 0xdd, 0x00, 0x00, 0xff, 0xfb };
        if (zerde.parseSlice(zerde.msgpack, []const Big, peak.allocator(), &claim)) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.OutOfMemory);
        try std.testing.expect(peak.largest <= most);
    }
    {
        var peak: PeakAllocator = .init(allocator);
        try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSlice(zerde.bin, []const Big, peak.allocator(), "\xff\xff\xff\xff\x0f"));
        try std.testing.expect(peak.largest <= most);
    }
    {
        // 63 nested arrays, each of which claims every byte that is left.
        var peak: PeakAllocator = .init(allocator);
        const input = try allocator.alloc(u8, 65536);
        defer allocator.free(input);
        @memset(input, 0x00);
        for (0..63) |level| {
            const at = level * 3;
            input[at] = 0x99;
            std.mem.writeInt(u16, input[at + 1 ..][0..2], @intCast(input.len - at - 3), .big);
        }
        if (zerde.parseSlice(zerde.cbor, nestedList(63), peak.allocator(), input)) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.OutOfMemory);
        try std.testing.expect(peak.largest <= most);
    }
    {
        const Item = struct {
            a: [2048]u8,
            pub const serde = .{ .deny_unknown_fields = true };
        };
        var peak: PeakAllocator = .init(allocator);
        var arena_state = std.heap.ArenaAllocator.init(peak.allocator());
        defer arena_state.deinit();
        var decoder = zerde.resumable.Decoder([]const Item, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
        try std.testing.expectError(error.UnexpectedType, decoder.feed("\x9a\x00\xff\xff\x00\x00"));
        try std.testing.expect(peak.largest <= most);
    }
}

test "the binary format holds a list of items without size to its input limit" {
    const Nothing = struct {};
    try std.testing.expectEqual(@as(usize, 1000), (try zerde.parseSlice(zerde.bin, []const Nothing, allocator, "\xe8\x07")).len);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSlice(zerde.bin, []const Nothing, allocator, "\xff\xff\xff\xff\x0f"));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSliceWith(zerde.bin, []const Nothing, allocator, "\xe8\x07", .{}, .{ .limits = .{ .max_input_bytes = 999 } }));
}

test "a list that grows as it is read has every item, whole and in chunks" {
    const Item = struct {
        a: u32,
        b: [4]u64,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const count = if (@sizeOf(usize) > 4) 100_000 else 20_000;
    const items = try allocator.alloc(Item, count);
    defer allocator.free(items);
    for (items, 0..) |*item, i| item.* = .{ .a = @intCast(i), .b = @splat(i * 7) };
    inline for (.{ zerde.cbor, zerde.msgpack, zerde.bin }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, items, .{}, if (Format == zerde.cbor) .{ .deterministic = true } else .{});
        const whole = try zerde.parseSlice(Format, []const Item, allocator, out.written());
        defer zerde.free(allocator, whole);
        try std.testing.expectEqualSlices(Item, items, whole);
        if (Format != zerde.cbor) continue;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var decoder = zerde.resumable.Decoder([]const Item, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
        var prng = std.Random.DefaultPrng.init(7);
        var at: usize = 0;
        while (at < out.written().len) {
            const n = @min(prng.random().intRangeAtMost(usize, 1, 40_000), out.written().len - at);
            _ = try decoder.feed(out.written()[at..][0..n]);
            at += n;
        }
        try std.testing.expectEqualSlices(Item, items, try decoder.finish());
    }
    // A sorted map grows the same way.
    const Map = zerde.SortedMap([64]u8);
    var map_items: std.ArrayList(Map.Entry) = .empty;
    defer map_items.deinit(allocator);
    var names: [2000][4]u8 = undefined;
    for (&names, 0..) |*name, i| {
        _ = try std.fmt.bufPrint(name, "{d:0>4}", .{i});
        try map_items.append(allocator, .{ .key = name, .value = @splat(@truncate(i)) });
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, Map{ .entries = map_items.items }, .{}, .{ .deterministic = true });
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const whole = try zerde.parseSlice(zerde.cbor, Map, arena_state.allocator(), out.written());
    try std.testing.expectEqualDeep(map_items.items, whole.entries);
    var decoder = zerde.resumable.Decoder(Map, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
    _ = try decoder.feed(out.written()[0..70_001]);
    _ = try decoder.feed(out.written()[70_001..]);
    try std.testing.expectEqualDeep(map_items.items, (try decoder.finish()).entries);
}

test "a resumable wire read allocates a long list once, so a region of the documented size holds it" {
    const Item = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 1 } } };
    };
    const T = struct {
        items: []const Item,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .items = .{ .max_len = 10_000 } } };
    };
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 40_000, .max_string_len = 8, .max_input_bytes = 200_000 } };
    const sizes = comptime wire.sizes(.resumable, T, .{}, read);
    // 10,000 spans take 80 KB, more than the first allocation of a list that grows.
    const items: [10_000]Item = @splat(.{ .s = "x" });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, T{ .items = &items }, .{}, .{ .deterministic = true });
    const region = try allocator.alignedAlloc(u8, .@"16", sizes.output);
    defer allocator.free(region);
    var decoder: wire.Resumable(T, .{}, read) = .init(region, @intFromPtr(region.ptr));
    _ = try decoder.feed(out.written());
    try std.testing.expectEqual(@as(u32, 10_000), (try decoder.finish()).value.items.len);
}

test "growing a list loses no item when an allocation fails" {
    const read = struct {
        fn run(failing: std.mem.Allocator, input: []const u8) !void {
            const value = try zerde.parseSlice(zerde.msgpack, []const struct { s: []const u8, pad: [40_000]u8 }, failing, input);
            zerde.free(failing, value);
        }
    }.run;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // Five items of 40 KB, whose first allocation has room for one of them and then for more.
    try out.writer.writeAll("\x95");
    for (0..5) |_| {
        try out.writer.writeAll("\x82\xa1s\xa2hi\xa3pad\xc5\x9c\x40");
        try out.writer.splatByteAll('x', 40_000);
    }
    try std.testing.checkAllAllocationFailures(moving_allocator, read, .{out.written()});
}
