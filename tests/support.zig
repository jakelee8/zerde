//! Types, samples and checks that more than one file of `tests/` uses.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

pub fn writeCbor(value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, serde_cfg, format_cfg);
    return out;
}

pub const strict = .{ .mode = .strict };

pub const WireLevel = enum(u8) { low = 1, high = 7 };

pub const WireRecord = struct {
    key: zerde.ByteString,
    kind: []const u8,
    revision: u64,
    meta: []const u8,
    note: ?zerde.ByteString = null,
    level: WireLevel,
    ratio: f32,
    flag: bool,
    pub const serde = .{
        .deny_unknown_fields = true,
        .enum_repr = .integer,
        .fields = .{
            .key = .{ .max_len = 8 },
            .kind = .{ .min_len = 1, .max_len = 16 },
            .meta = .{ .max_len = 16 },
            .note = .{ .optional = .absent, .max_len = 8 },
        },
    };
};

pub const WireEffect = union(enum) {
    put: WireRecord,
    delete: zerde.ByteString,
    noop,
};

pub const WireMsg = struct {
    id: [4]u8,
    effects: []const WireEffect,
    grid: []const []const u16,
    pair: [2]u16,
    first: ?WireEffect = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .effects = .{ .max_len = 4 },
        .grid = .{ .max_len = 3, .elem = .{ .max_len = 4 } },
        .first = .{ .optional = .absent },
    } };
};

pub fn sampleMsg() WireMsg {
    const efs = [_]WireEffect{
        .{ .put = .{ .key = .{ .bytes = "k1" }, .kind = "note", .revision = 9, .meta = "m", .note = .{ .bytes = "n" }, .level = .high, .ratio = 0.5, .flag = true } },
        .{ .delete = .{ .bytes = "gone" } },
        .noop,
        .{ .put = .{ .key = .{ .bytes = "k2" }, .kind = "x", .revision = 1, .meta = "m", .note = null, .level = .low, .ratio = -1, .flag = false } },
    };
    const grid = [_][]const u16{ &.{ 1, 2 }, &.{}, &.{3} };
    return .{ .id = .{ 1, 2, 3, 4 }, .effects = &efs, .grid = &grid, .pair = .{ 5, 6 }, .first = .noop };
}

/// Every window of the resumable write of `value`, joined; each is checked to be no longer than the window and to
/// make progress.
pub fn writeInWindows(comptime Format: type, comptime T: type, value: T, comptime serde_cfg: anytype, comptime format_cfg: anytype, window_len: usize) ![]u8 {
    var resumed = zerde.resumable.Writer(Format, T, serde_cfg, format_cfg).init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try resumed.fill(value, window);
        try std.testing.expect(filled.len <= window_len);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
        try std.testing.expect(filled.len > 0);
    }
    // After the last window there is nothing more.
    try std.testing.expectEqual(@as(usize, 0), (try resumed.fill(value, window)).len);
    return out.toOwnedSlice(allocator);
}

/// The resumable write equals `serializeWith` for windows of every size from the smallest to a few hundred bytes, and one
/// that holds all of it.
pub fn expectWindows(comptime Format: type, comptime T: type, value: T, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try zerde.serializeWith(Format, &whole.writer, value, serde_cfg, format_cfg);
    const min = zerde.resumable.Writer(Format, T, serde_cfg, format_cfg).min_window;
    var size: usize = min;
    while (size < min + 300) : (size += 1) {
        const got = try writeInWindows(Format, T, value, serde_cfg, format_cfg, size);
        defer allocator.free(got);
        try std.testing.expectEqualSlices(u8, whole.written(), got);
    }
    const all = try writeInWindows(Format, T, value, serde_cfg, format_cfg, whole.written().len + min);
    defer allocator.free(all);
    try std.testing.expectEqualSlices(u8, whole.written(), all);
}

pub const Resumed = struct {
    text: []const u8,
    blob: zerde.ByteString,
    tail: ?[]const u8 = null,
    raw: zerde.json.Raw,
    numbers: []const i64,
    pub const serde = .{ .fields = .{ .tail = .{ .optional = .absent } } };
};

pub const chunk_read = .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 64, .max_items = 256 };

/// The value `input` reads as when it arrives in pieces cut at `cuts` (ascending offsets), from an arena.
pub fn readInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) !T {
    var decoder = zerde.resumable.Decoder(T, serde_cfg, read_cfg).init(.{}, arena);
    var start: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[start..cut]);
        start = cut;
    }
    _ = try decoder.feed(input[start..]);
    return decoder.finish();
}

/// The deterministic CBOR of `value`, owned by the caller.
pub fn deterministicBytes(comptime T: type, comptime serde_cfg: anytype, value: T) ![]u8 {
    var out = try writeCbor(value, serde_cfg, .{ .deterministic = true });
    return out.toOwnedSlice();
}

pub const ChunkInner = struct {
    a: u8,
    b: ?[]const u8 = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .optional = .absent } } };
};

pub const ChunkKind = enum { alpha, beta, gamma_long_name };

pub const ChunkLevel = enum(u8) { low = 1, high = 200 };

pub const ChunkChoice = union(enum) {
    bare,
    num: u32,
    text: []const u8,
    inner: ChunkInner,
    list: []const u16,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const ChunkInts = union(enum) {
    zero,
    one: u8,
    two: []const u8,
    three: ChunkInner,
    pub const serde = .{ .fields = .{ .zero = .{ .key = 0 }, .one = .{ .key = 1 }, .two = .{ .key = 2 }, .three = .{ .key = 300 } } };
};

pub const ChunkMeta = struct {
    name: []const u8,
    kind: ChunkKind,
    level: ChunkLevel,
    ratio: f64,
    small: f32,
    flag: bool,
    count: i64,
    digest: [8]u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    opt_raw: ?zerde.cbor.Raw = null,
    maybe: ?ChunkInner = null,
    labels: zerde.SortedMap(u32) = .{ .entries = &.{} },
    choices: []const ChunkChoice,
    ints: []const ChunkInts,
    nested: []const []const ChunkInner,
    fixed: [3]ChunkInner,
    boxed: *const ChunkInner,
    pub const serde = .{ .deny_unknown_fields = true, .enum_repr = .name, .fields = .{
        .name = .{ .min_len = 1, .max_len = 40 },
        .level = .{},
        .raw = .{ .max_len = 60 },
        .opt_raw = .{ .max_len = 60, .optional = .absent },
        .maybe = .{ .optional = .absent },
        .labels = .{ .max_len = 8 },
        .choices = .{ .max_len = 8 },
        .nested = .{ .max_len = 4, .elem = .{ .max_len = 4 } },
        .count = .{ .min = -1000, .max = 1000 },
    } };
};

pub const chunk_choices = [_]ChunkChoice{ .bare, .{ .num = 70000 }, .{ .text = "a longer text than a head holds, over twenty-four bytes" }, .{ .inner = .{ .a = 1, .b = "bee" } }, .{ .list = &.{ 1, 300, 70 } } };

pub const chunk_ints = [_]ChunkInts{ .zero, .{ .one = 9 }, .{ .two = "ii" }, .{ .three = .{ .a = 3 } } };

pub const chunk_row = [_]ChunkInner{ .{ .a = 1 }, .{ .a = 2, .b = "x" } };

pub const chunk_nested = [_][]const ChunkInner{ &chunk_row, &.{}, &chunk_row };

pub const chunk_entries = [_]zerde.SortedMap(u32).Entry{
    .{ .key = "b", .value = 2 },
    .{ .key = "cc", .value = 70000 },
    .{ .key = "aaa", .value = 0 },
};

pub fn sampleChunkMeta() ChunkMeta {
    return .{
        .name = "chunked meta",
        .kind = .gamma_long_name,
        .level = .high,
        .ratio = 0.1,
        .small = 2.5,
        .flag = true,
        .count = -300,
        .digest = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
        .blob = .{ .bytes = "a byte string of more than twenty-four bytes" },
        // {"a": 1, "c": {"x": h'0102'}, "bb": [1, 2, 3]}
        .raw = .{ .bytes = &.{ 0xa3, 0x61, 'a', 0x01, 0x61, 'c', 0xa1, 0x61, 'x', 0x42, 0x01, 0x02, 0x62, 'b', 'b', 0x83, 0x01, 0x02, 0x03 } },
        .opt_raw = .{ .bytes = &.{ 0x82, 0xf9, 0x3e, 0x00, 0x20 } },
        .maybe = .{ .a = 7, .b = "present" },
        .labels = .{ .entries = &chunk_entries },
        .choices = &chunk_choices,
        .ints = &chunk_ints,
        .nested = &chunk_nested,
        .fixed = .{ .{ .a = 1 }, .{ .a = 2, .b = "two" }, .{ .a = 3 } },
        .boxed = &.{ .a = 4, .b = "boxed" },
    };
}

/// The result of a read, as a value or as its error, to compare the two reads.
pub fn Outcome(comptime T: type) type {
    return union(enum) { value: T, err: anyerror };
}

pub fn wholeOutcome(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8) Outcome(T) {
    const value = zerde.cbor.parseSliceWith(T, arena, input, serde_cfg, read_cfg) catch |err| return .{ .err = err };
    return .{ .value = value };
}

pub fn chunkedOutcome(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) Outcome(T) {
    const value = readInChunks(T, serde_cfg, read_cfg, arena, input, cuts) catch |err| return .{ .err = err };
    return .{ .value = value };
}

/// What `value` reads back as from the text that `Format` writes for it.
pub fn expectWritesBack(comptime Format: type, comptime T: type, value: T, comptime format_cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(Format, &out.writer, value, .{}, format_cfg);
    const back = zerde.parseSlice(Format, T, allocator, out.written()) catch |err| {
        std.debug.print("{s} for: {f}\n", .{ @errorName(err), std.zig.fmtString(out.written()) });
        return err;
    };
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(value, back);
}

/// The seconds of processor time that `call` takes.
pub fn secondsOf(call: anytype) !f64 {
    const io = std.testing.io;
    const start = std.Io.Timestamp.now(io, .cpu_process);
    try call.run();
    return @as(f64, @floatFromInt(start.durationTo(std.Io.Timestamp.now(io, .cpu_process)).nanoseconds)) / std.time.ns_per_s;
}

/// A document of 80,000 keys, in three orders, gives its first and last member in under a second, and a repeated key is found.
pub fn expectLargeTable(comptime Format: type, comptime separator: []const u8) !void {
    const count = 80_000;
    const order = try allocator.alloc(u32, count);
    defer allocator.free(order);
    var prng = std.Random.DefaultPrng.init(7);
    for (0..3) |direction| {
        for (order, 0..) |*slot, i| slot.* = @intCast(if (direction == 1) count - 1 - i else i);
        if (direction == 2) prng.random().shuffle(u32, order);
        var input: std.Io.Writer.Allocating = .init(allocator);
        defer input.deinit();
        for (order) |key| try input.writer.print("k{d:0>6}" ++ separator ++ "{d}\n", .{ key, key });
        const started = std.Io.Clock.awake.now(std.testing.io);
        const doc = try zerde.parseSlice(Format, struct { k000000: u32, k079999: u32 }, allocator, input.written());
        const elapsed = started.durationTo(std.Io.Clock.awake.now(std.testing.io));
        try std.testing.expectEqual(@as(u32, 0), doc.k000000);
        try std.testing.expectEqual(@as(u32, count - 1), doc.k079999);
        if (@import("builtin").mode == .fast) try std.testing.expect(elapsed.toMilliseconds() < 1000);
        // A repeat of the first, a middle and the last key.
        for ([_]u32{ order[0], order[count / 3], order[count - 1] }) |key| {
            const end = input.written().len;
            try input.writer.print("k{d:0>6}" ++ separator ++ "0\n", .{key});
            try std.testing.expectError(error.DuplicateField, zerde.parseSlice(Format, struct {}, allocator, input.written()));
            input.shrinkRetainingCapacity(end);
        }
    }
}
