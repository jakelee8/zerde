//! Time and memory that an input could choose.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const secondsOf = support.secondsOf;
const expectJsonText = support.expectJsonText;
const expectCborError = support.expectCborError;
const check = support.check;
const wire = support.wire;
const transcodeFromJson = support.transcodeFromJson;

// ---- costs that an input could choose --------------------------------------------------------------------------

/// An allocator that counts the bytes it was asked for and the most that were in use.
const Counting = struct {
    child: std.mem.Allocator = allocator,
    total: usize = 0,
    used: usize = 0,
    peak: usize = 0,

    fn allocatorOf(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn note(self: *Counting, old: usize, new: usize) void {
        self.total += new -| old;
        self.used = self.used - old + new;
        self.peak = @max(self.peak, self.used);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.note(0, len);
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, len, ret)) return false;
        self.note(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.child.rawRemap(memory, alignment, len, ret) orelse return null;
        self.note(memory.len, len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret);
        self.note(memory.len, 0);
    }
};

test "ZON names that collide in Zig's own hash table cost what other names cost" {
    // Wyhash with seed 0 multiplies by zero for these, whatever the other bytes are.
    var seconds: [2]f64 = undefined;
    for (&seconds, [_][2][]const u8{ .{ "\\xd1~\\x04\\xe7", "\\xdb(\\xb4\\xa1" }, .{ "\\xd1~\\x03\\xe7", "\\xdb(\\xb4\\xa0" } }) |*time, parts| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, ".{ .x = .{");
        for (0..20_000) |index| try input.print(allocator, ".@\"{s}{x:0>4}{s}AAAA\"=1,", .{ parts[0], index, parts[1] });
        try input.appendSlice(allocator, "} }");
        const Call = struct {
            input: []const u8,
            pub fn run(self: @This()) !void {
                _ = try zerde.parseSlice(zerde.zon, struct {}, allocator, self.input);
            }
        };
        time.* = try secondsOf(Call{ .input = input.items });
    }
    try std.testing.expect(seconds[1] < 4 * seconds[0] + 0.05);
}

test "ZON refuses a document of errors at the first, with memory near what the text takes" {
    // Words that are no value, which the tree holds, and values without a comma, which Zig's parser would list one by one. The last number is the
    // most bytes of memory for each byte of text.
    for ([_]struct { []const u8, usize, usize }{ .{ "x,", 2, 60 }, .{ "1 1,", 4, 20 } }) |case| {
        const item, const offset, const most = case;
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, ".{");
        for (0..50_000) |_| try input.appendSlice(allocator, item);
        try input.appendSlice(allocator, "}");
        var counting: Counting = .{};
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.ParseZon, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, counting.allocatorOf(), input.items, &diagnostic, .{}, .{}));
        try std.testing.expectEqual(@as(?usize, offset), diagnostic.location.offset);
        try std.testing.expect(counting.peak < most * input.items.len);
    }
}

test "ZON refuses what is not ZON in a field that nothing declares, and says where" {
    for ([_]struct { []const u8, usize }{
        .{ ".{ .x = y }", 8 },         .{ ".{ .x = Foo{ .a = 1 } }", 8 },        .{ ".{ .x = a.B{1} }", 9 },                        .{ ".{ .x = -y }", 8 },     .{ ".{ .x = -0 }", 9 },          .{ ".{ .x = 01 }", 8 },
        .{ ".{ .x = 1__0 }", 10 },     .{ ".{ .x = 0b12 }", 11 },                .{ ".{ .x = 'ab' }", 10 },                         .{ ".{ .x = 1 + 1 }", 10 }, .{ ".{ .x = (1) }", 8 },         .{ ".{ .x = {} }", 8 },
        .{ ".{ .x = @\"true\" }", 8 }, .{ ".{ .x = .{ .a = 1, .a = 2 } }", 12 }, .{ ".{ .x = .{ .a = 1, .@\"\\x61\" = 2 } }", 12 }, .{ ".{ .@\"\" = 1 }", 4 },  .{ ".{ .@\"a\\x00\" = 1 }", 4 }, .{ ".{ .@\"a\\q\" = 1 }", 8 },
        .{ ".{ .x = -\"a\" }", 8 },    .{ ".{ .x = .@\"\\q\" }", 12 },
    }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.ParseZon, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, case[0], &diagnostic, .{}, .{}));
        errdefer std.debug.print("{s}: {?d}\n", .{ case[0], diagnostic.location.offset });
        try std.testing.expectEqual(@as(?usize, case[1]), diagnostic.location.offset);
    }
}

test "ZON finds a repeated name among many, in any spelling, and reads the names between" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, ".{");
    for (0..40) |index| try input.print(allocator, ".n{d} = {d}, .@\"\\x6d{d}\" = {d},", .{ index, index, index, index });
    const len = input.items.len;
    try input.appendSlice(allocator, "}");
    const value = try zerde.parseSlice(zerde.zon, struct { n39: u8, m0: u8, m39: u8 }, allocator, input.items);
    try std.testing.expectEqual(.{ @as(u8, 39), @as(u8, 0), @as(u8, 39) }, .{ value.n39, value.m0, value.m39 });
    for ([_][]const u8{ ".n20 = 1}", ".m20 = 1}", ".@\"\\x6e7\" = 1}" }) |tail| {
        input.shrinkRetainingCapacity(len);
        try input.appendSlice(allocator, tail);
        try std.testing.expectError(error.ParseZon, zerde.parseSlice(zerde.zon, struct {}, allocator, input.items));
    }
}

test "ZON reads an integer in every base into integer and float fields of every width" {
    inline for (.{ f16, f32, f64, f80, f128 }) |F| {
        inline for (.{ .{ "0b101", 5 }, .{ "0o17", 15 }, .{ "-0x10", -16 }, .{ "1_000", 1000 }, .{ "'a'", 97 }, .{ "-7", -7 } }) |case| {
            try std.testing.expectEqual(@as(F, case[1]), try zerde.parseSlice(zerde.zon, F, allocator, case[0]));
            try std.testing.expectEqual(@as(i32, case[1]), try zerde.parseSlice(zerde.zon, i32, allocator, case[0]));
        }
    }
    try std.testing.expectEqual(@as(f64, 2.1793040759636142e20), try zerde.parseSlice(zerde.zon, f64, allocator, "0xbd064571069369ab2"));
    try std.testing.expectEqual(@as(f64, 11.814031068331326), try zerde.parseSlice(zerde.zon, f64, allocator, "0xb.d064571069369ab2"));
    try std.testing.expectEqual(@as(f64, 0x1p66), try zerde.parseSlice(zerde.zon, f64, allocator, "0o10000000000000000000000"));
    try std.testing.expectEqual(@as(i128, std.math.minInt(i128)), try zerde.parseSlice(zerde.zon, i128, allocator, "-0x80000000000000000000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, i128, allocator, "0x80000000000000000000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, u64, allocator, "0x10000000000000000"));
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSlice(zerde.zon, u8, allocator, "-1"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.zon, f16, allocator, "65536"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.zon, f128, allocator, "1e5000"));
}

const OpenCode = enum(u16) { ok = 1, _ };

const OpenSigned = enum(i32) { ok = 1, _ };

test "every value of a non-exhaustive enum has a place on the wire, named or not" {
    try std.testing.expectEqual(u16, wire.Wire(OpenCode));
    try std.testing.expectEqual(i32, wire.Wire(OpenSigned));
    try std.testing.expectEqual(u8, wire.Wire(enum(u3) { a, _ }));
    try std.testing.expectEqual(u64, wire.Wire(enum(usize) { a, _ }));
    try std.testing.expectEqual(i64, wire.Wire(enum(isize) { a, _ }));
    try std.testing.expectEqual(i64, wire.Wire(enum(c_int) { a, _ }));
    try std.testing.expectEqual(u8, wire.Wire(enum(u16) { a, b = 255 }));
    var buffer: [64]u8 align(16) = undefined;
    const base = @intFromPtr(&buffer);
    const memory: wire.Memory = .{ .base = base, .regions = &.{&buffer} };
    inline for (.{ OpenCode, OpenSigned }) |E| {
        const T = struct { code: E };
        const Tag = @typeInfo(E).@"enum".tag_type;
        inline for (.{ std.math.minInt(Tag), 1, 257, std.math.maxInt(Tag) }) |number| {
            var arena = std.heap.FixedBufferAllocator.init(&buffer);
            const json = std.fmt.comptimePrint("{{\"code\":{d}}}", .{number});
            const got = try wire.decode(zerde.json, T, &arena, base, json, .{ .enum_repr = .integer }, .{});
            try std.testing.expectEqual(@as(Tag, number), got.code);
            const back = try wire.fromWire(T, null, arena.allocator(), memory, got);
            try std.testing.expectEqual(@as(Tag, number), @backingInt(back.code));
            try std.testing.expectEqual(got, try wire.toWire(T, arena.allocator(), base, back));
        }
    }
}

test "a check under a wire read sees the sentinel of an array" {
    const Named = struct {
        name: [4:7]u16,
        pub fn check(self: @This()) !void {
            if (self.name[4] != 7) return error.NoSentinel;
        }
    };
    var buffer: [64]u8 align(16) = undefined;
    @memset(&buffer, 0);
    var arena = std.heap.FixedBufferAllocator.init(&buffer);
    const got = try wire.decode(zerde.json, Named, &arena, @intFromPtr(&buffer), "{\"name\":[1,1,1,1]}", .{}, .{});
    try std.testing.expectEqual([4]u16{ 1, 1, 1, 1 }, got.name);
}

/// A member whose hook reads a type with extras into memory that is gone when the hook returns.
fn Passing(comptime Raw: type) type {
    return struct {
        count: u8,
        const Inner = struct {
            a: u8,
            rest: Raw,
            pub const serde = .{ .extras = "rest" };
        };
        pub fn zerdeDecode(_: std.mem.Allocator, reader: anytype) anyerror!@This() {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            return .{ .count = (try reader.readTyped(Inner, arena.allocator(), .{})).a };
        }
    };
}

test "a decode hook may read a type with extras through an allocator of its own" {
    const Json = struct {
        items: []const Passing(zerde.json.Raw),
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const json = try zerde.parseSlice(zerde.json, Json, allocator, "{\"items\":[{\"a\":1,\"long_name\":2},{\"a\":2,\"b\":[3]}],\"z\":4}");
    defer zerde.free(allocator, json);
    try std.testing.expectEqual(@as(u8, 2), json.items[1].count);
    try std.testing.expectEqualStrings("{\"z\":4}", json.rest.bytes);

    const Cbor = struct {
        items: []const Passing(zerde.cbor.Raw),
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const cbor = try zerde.parseSlice(zerde.cbor, Cbor, allocator, &.{ 0xa2, 0x65, 'i', 't', 'e', 'm', 's', 0x82, 0xa2, 0x61, 'a', 1, 0x61, 'b', 2, 0xa2, 0x61, 'a', 2, 0x61, 'c', 3, 0x61, 'z', 4 });
    defer zerde.free(allocator, cbor);
    try std.testing.expectEqual(@as(u8, 2), cbor.items[1].count);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 4 }, cbor.rest.bytes);
}

test "an extra may not stand in for a declared member that a write in key order leaves out" {
    const Json = struct {
        a: ?u8 = null,
        d: u8,
        z: ?u8 = null,
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest", .omit_null_fields = true };
    };
    const Cbor = struct {
        a: ?u8 = null,
        d: u8,
        z: ?u8 = null,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest", .omit_null_fields = true };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_][]const u8{ "{\"a\":1}", "{\"z\":1}" }) |rest| {
        inline for (.{ false, true }) |canonical| {
            try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, Json{ .d = 2, .rest = .{ .bytes = rest } }, .{}, .{ .canonical = canonical }));
        }
    }
    for ([_]u8{ 'a', 'z' }) |name| {
        const rest = [_]u8{ 0xa1, 0x61, name, 1 };
        inline for (.{ false, true }) |deterministic| {
            try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, Cbor{ .d = 2, .rest = .{ .bytes = &rest } }, .{}, .{ .deterministic = deterministic }));
        }
    }
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Json{ .d = 2, .rest = .{ .bytes = "{\"b\":1,\"e\":3}" } }, .{}, .{ .canonical = true });
    try std.testing.expectEqualStrings("{\"b\":1,\"d\":2,\"e\":3}", out.written());
}

test "extras that a write merges among the declared members ascend, also after the last member" {
    const T = struct {
        m: u8,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Case = struct { keys: *const [2]u8, merged: ?anyerror };
    for ([_]Case{
        .{ .keys = "ab", .merged = null },                           .{ .keys = "yz", .merged = null },
        .{ .keys = "ba", .merged = error.NonDeterministicEncoding }, .{ .keys = "zy", .merged = error.NonDeterministicEncoding },
        .{ .keys = "za", .merged = error.NonDeterministicEncoding }, .{ .keys = "aa", .merged = error.DuplicateField },
        .{ .keys = "zz", .merged = error.DuplicateField },
    }) |case| {
        const value: T = .{ .m = 1, .rest = .{ .bytes = &.{ 0xa2, 0x61, case.keys[0], 1, 0x61, case.keys[1], 2 } } };
        out.clearRetainingCapacity();
        const written = zerde.serializeWith(zerde.cbor, &out.writer, value, .{ .field_order = .encoded_key }, .{});
        if (case.merged) |err| {
            try std.testing.expectError(err, written);
            // The check comes before the first byte of the map.
            try std.testing.expectEqual(0, out.written().len);
        } else {
            try written;
            zerde.free(allocator, try zerde.parseSlice(zerde.cbor, T, allocator, out.written()));
        }
    }
}

test "a resumable decoder may move between two chunks" {
    const T = struct {
        hash: [6]u8,
        tail: [2:9]u8,
        name: []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var out = try writeCbor(T{ .hash = "abcdef".*, .tail = .{ 'g', 'h' }, .name = "ijk" }, .{}, .{ .deterministic = true });
    defer out.deinit();
    const Decoder = zerde.resumable.Decoder(T, .{}, cfg);
    var current = try allocator.create(Decoder);
    current.* = Decoder.init(.{}, arena.allocator());
    defer allocator.destroy(current);
    for (out.written()) |byte| {
        _ = try current.feed(&.{byte});
        const next = try allocator.create(Decoder);
        next.* = current.*;
        current.* = undefined;
        allocator.destroy(current);
        current = next;
    }
    const got = try current.finish();
    try std.testing.expectEqualStrings("abcdef", &got.hash);
    try std.testing.expectEqualStrings("gh", &got.tail);
    try std.testing.expectEqual(@as(u8, 9), got.tail[2]);
    try std.testing.expectEqualStrings("ijk", got.name);
}

test "a resumable read takes memory for a string as its bytes arrive" {
    const cfg = .{ .mode = zerde.cbor.Mode.strict };
    const len = 1_000_000;
    var counting: Counting = .{};
    var arena: std.heap.ArenaAllocator = .init(counting.allocatorOf());
    defer arena.deinit();
    var decoder = zerde.resumable.Decoder([]const u8, .{}, cfg).init(.{}, arena.allocator());
    // The head of a text of a million bytes, and none of them.
    try std.testing.expect(!try decoder.feed(&.{ 0x7a, 0x00, 0x0f, 0x42, 0x40 }));
    try std.testing.expect(counting.peak <= 128 * 1024);
    const text = try allocator.alloc(u8, len);
    defer allocator.free(text);
    for (text, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    var at: usize = 0;
    while (at < len) : (at += 999) {
        const done = try decoder.feed(text[at..@min(len, at + 999)]);
        try std.testing.expectEqual(at + 999 >= len, done);
    }
    try std.testing.expectEqualStrings(text, try decoder.finish());
}

test "nested container keys are made canonical once, and a repeat inside one is found" {
    const Skips = struct { a: ?u8 = null };
    // {"b": {{...{h'00...': 0}...: 0}: 0}}: each map is the key of the one around it.
    const depth = 120;
    const payload = 20_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'b' });
    try input.appendNTimes(allocator, 0xa1, depth);
    try input.appendSlice(allocator, &.{ 0x59, payload >> 8, payload & 0xff });
    try input.appendNTimes(allocator, 0, payload + depth);
    var counting: Counting = .{};
    _ = try zerde.parseSlice(zerde.cbor, Skips, counting.allocatorOf(), input.items);
    try std.testing.expect(counting.total < 20 * payload);
    // The two inner maps with the keys 1 and 1 (`0x18 0x01` is another spelling), as a key and as a key in a key.
    const repeat = [_]u8{ 0xa2, 0x01, 0x00, 0x18, 0x01, 0x00 };
    try expectCborError(Skips, error.DuplicateField, &([_]u8{ 0xa1, 0x61, 'b', 0xa1 } ++ repeat ++ [_]u8{0x00}));
    try expectCborError(Skips, error.DuplicateField, &([_]u8{ 0xa1, 0x61, 'b', 0xa1, 0xa1 } ++ repeat ++ [_]u8{ 0x00, 0x00 }));
    // A map that comes after such a key records its own keys again.
    try expectCborError(Skips, error.DuplicateField, &.{ 0xa1, 0x61, 'b', 0xa3, 0xa1, 0x01, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00 });
    // Entries in order and out of order give one key.
    try expectCborError(Skips, error.DuplicateField, &.{ 0xa1, 0x61, 'b', 0xa2, 0xa2, 0x01, 0x00, 0x02, 0x00, 0x00, 0xa2, 0x02, 0x00, 0x01, 0x00, 0x00 });
}

test "canonicalizeInto reads a key in chunks once, however many of them are empty" {
    const others = 20_000;
    const chunks = 200_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{0xbf});
    for (0..others) |index| {
        // The key in chunks sorts among the middle of the others.
        if (index == others / 2) {
            try input.appendSlice(allocator, &.{ 0x5f, 0x42, 0x80, 0x00 });
            try input.appendNTimes(allocator, 0x40, chunks);
            try input.appendSlice(allocator, &.{ 0x41, 0x01, 0xff, 0x00 });
        }
        const key: u16 = @truncate(index *% 40503);
        try input.appendSlice(allocator, &.{ 0x43, @intCast(key >> 8), @intCast(key & 0xff), 0x00, 0x00 });
    }
    try input.append(allocator, 0xff);
    const dst = try allocator.alloc(u8, input.items.len);
    defer allocator.free(dst);
    const scratch = try allocator.alloc(u8, zerde.cbor.canonicalScratchSize(others + 1));
    defer allocator.free(scratch);
    const expected = try zerde.cbor.canonicalize(allocator, input.items);
    defer allocator.free(expected);
    const Call = struct {
        dst: []u8,
        scratch: []u8,
        input: []const u8,
        expected: []const u8,
        pub fn run(self: @This()) !void {
            // An output of exactly the result's length has room for the joined keys.
            try std.testing.expectEqualSlices(u8, self.expected, try zerde.cbor.canonicalizeInto(self.dst[0..self.expected.len], self.scratch, self.input));
        }
    };
    // Some 20,000 comparisons with the long key, each a walk over 200,000 chunks, would be billions of steps.
    try std.testing.expect(try secondsOf(Call{ .dst = dst, .scratch = scratch, .input = input.items, .expected = expected }) < 5);
}

test "a long key over many tables gives TOML in proportion to the Value" {
    const key: [10_000]u8 = @splat('k');
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(allocator);
    try json.print(allocator, "{{\"{s}\":[{{}}", .{key});
    for (1..100_000) |_| try json.appendSlice(allocator, ",{}");
    try json.appendSlice(allocator, "]}");
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try transcodeFromJson(zerde.toml, json.items, &counter.writer);
    try std.testing.expect(counter.fullCount() < 2 * json.items.len);
    // The worst case: the longest path that a header has.
    json.clearRetainingCapacity();
    try json.print(allocator, "{{\"{s}\":[{{}}", .{key[0..128]});
    for (1..100_000) |_| try json.appendSlice(allocator, ",{}");
    try json.appendSlice(allocator, "]}");
    const before = counter.fullCount();
    try transcodeFromJson(zerde.toml, json.items, &counter.writer);
    try std.testing.expect(counter.fullCount() - before <= 45 * json.items.len);
}

test "max_items counts the keys and values of a TOML and a YAML document, as in JSON" {
    // The root, two keys and two values in it, two items, and the key and value of the table: 9.
    inline for (.{
        .{ zerde.json, "{\"a\":[1,2],\"t\":{\"b\":3}}" }, .{ zerde.toml, "a = [1, 2]\n[t]\nb = 3\n" }, .{ zerde.toml, "a = [1, 2]\nt.b = 3\n" }, .{ zerde.yaml, "a: [1, 2]\nt:\n  b: 3\n" }, .{ zerde.yaml, "a:\n  - 1\n  - 2\nt:\n  b: 3\n" },
    }) |case| {
        const Items = struct { a: [2]u16, t: struct { b: u8 } };
        const got = try zerde.parseSliceWith(case[0], Items, allocator, case[1], .{}, .{ .max_items = 9 });
        try std.testing.expectEqual(@as(u8, 3), got.t.b);
        try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(case[0], Items, allocator, case[1], .{}, .{ .max_items = 8 }));
    }
}

test "a long dotted TOML path takes the memory of one place for each table" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.append(allocator, '[');
    for (0..20_000) |_| try input.appendSlice(allocator, "a.");
    try input.appendSlice(allocator, "a]\n");
    var counting: Counting = .{};
    _ = try zerde.parseSlice(zerde.toml, struct {}, counting.allocatorOf(), input.items);
    try std.testing.expect(counting.peak < 110 * input.items.len);
}

test "a diagnostic for an integer type that i128 does not hold names no limit" {
    inline for (.{ u128, u200, i256 }) |T| try expectRangeText(T, "value is out of range");
    try expectRangeText(u64, "value must be within [0, 18446744073709551615]");
    try expectRangeText(i128, "value must be within [-170141183460469231731687303715884105728, 170141183460469231731687303715884105727]");
}

fn expectRangeText(comptime T: type, expected: []const u8) !void {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSliceWithDiagnostics(zerde.json, struct { n: T }, allocator, "{\"n\":1e80}", &diagnostic, .{}, .{}));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try diagnostic.format(&out.writer, error.IntegerOverflow);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), expected));
}

test "a streaming canonical JSON write refuses a repeated empty key" {
    const Pairs = struct {
        second: []const u8,
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.beginMap(2);
            try encoder.writeText("");
            try encoder.writeInt(0);
            try encoder.writeText(self.second);
            try encoder.writeInt(1);
            try encoder.endMap();
        }
    };
    try expectJsonText("{\"\":0,\"a\":1}", Pairs{ .second = "a" }, .{}, .{ .canonical = true });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, Pairs{ .second = "" }, .{}, .{ .canonical = true }));
}

test "YAML reads deep flow collections, blank lines in a scalar and long folded scalars in proportion to the text" {
    const size = 1 << 20;
    const Case = struct { []const u8, []const u8, []const u8, ?anyerror };
    const cases = [_]Case{
        // Start, what repeats up to `size` bytes, end, and the error of the read.
        .{ "a: ", "[", "", error.YamlNestingTooDeep },
        .{ "a: ", "{b: ", "", error.YamlNestingTooDeep },
        .{ "a: |\n", "\n", "  x\n", null },
        .{ "a: >+\n x\n", "\n", "", null },
        .{ "a: \"x\n", "\n", "  y\"\n", null },
        .{ "a: x\n", "\n", "  y\n", null },
        // The blank lines that no scalar takes are read twice.
        .{ "a: x\n", "\n", "b: 1\n", null },
        .{ "a: x\n", " y\n", "", null },
        .{ "a: >\n", " y\n", "", null },
        .{ "a: \"", "y\\\n ", "\"\n", null },
        .{ "a: [x", "\n # c\n", " ]\n", null },
    };
    for (cases) |case| {
        const start, const repeated, const end, const refusal = case;
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, start);
        while (input.items.len < size) try input.appendSlice(allocator, repeated);
        try input.appendSlice(allocator, end);

        var counting: Counting = .{};
        const started = std.Io.Clock.awake.now(std.testing.io);
        const result = zerde.value.parseSlice(zerde.yaml, counting.allocatorOf(), input.items);
        const elapsed = started.durationTo(std.Io.Clock.awake.now(std.testing.io));
        if (@import("builtin").mode == .fast) try std.testing.expect(elapsed.toMilliseconds() < 200);
        if (refusal) |expected| {
            try std.testing.expectError(expected, result);
        } else {
            var value = try result;
            value.deinit(counting.allocatorOf());
        }
        errdefer std.debug.print("{s}{s}...: {d} bytes at the peak\n", .{ start, repeated, counting.peak });
        // The document and the value each hold the text of a scalar once, in a list that grows by half.
        try std.testing.expect(counting.peak <= 5 * input.items.len);
        try std.testing.expectEqual(@as(usize, 0), counting.used);
    }
}

test "a YAML read of 128 open containers runs on a small stack" {
    const Read = struct {
        fn run(input: []const u8, result: *anyerror!void) void {
            var value = zerde.value.parseSlice(zerde.yaml, allocator, input) catch |err| {
                result.* = err;
                return;
            };
            value.deinit(allocator);
        }
    };
    const depth = 128;
    // A number that no shortcut converts, so that the innermost read is the deepest one.
    const leaf = "1_234.567890123456789012345";
    var inputs: [5]std.ArrayList(u8) = @splat(.empty);
    defer for (&inputs) |*input| input.deinit(allocator);
    // Block mappings by their keys and by `? `, block sequences, flow sequences and flow mappings.
    for (0..depth) |level| {
        try inputs[0].appendNTimes(allocator, ' ', level);
        try inputs[0].appendSlice(allocator, if (level + 1 == depth) "a: " ++ leaf else "a:\n");
        try inputs[1].appendNTimes(allocator, ' ', level * 2);
        try inputs[1].appendSlice(allocator, "? a\n");
        try inputs[1].appendNTimes(allocator, ' ', level * 2);
        try inputs[1].appendSlice(allocator, if (level + 1 == depth) ": " ++ leaf else ":\n");
        try inputs[2].appendSlice(allocator, "- ");
        try inputs[3].append(allocator, '[');
        try inputs[4].appendSlice(allocator, "{a: ");
    }
    try inputs[2].appendSlice(allocator, leaf);
    try inputs[3].appendSlice(allocator, leaf);
    try inputs[3].appendNTimes(allocator, ']', depth);
    try inputs[4].appendSlice(allocator, leaf);
    try inputs[4].appendNTimes(allocator, '}', depth);

    const stack_size = if (@import("builtin").mode == .debug) 512 << 10 else 128 << 10;
    for (inputs) |input| {
        var result: anyerror!void = {};
        const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Read.run, .{ input.items, &result });
        thread.join();
        try result;
    }
}

test "a YAML read looks for the characters that only quotes may hold once, not at every quoted scalar" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..100_000) |_| try input.appendSlice(allocator, "- ''\n");
    const Read = struct {
        input: []const u8,

        pub fn run(self: @This()) !void {
            var value = try zerde.value.parseSlice(zerde.yaml, allocator, self.input);
            value.deinit(allocator);
        }
    };
    // Once per scalar it would read some 25 GB.
    try std.testing.expect(try secondsOf(Read{ .input = input.items }) < 2);
}
