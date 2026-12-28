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

pub const strict: zerde.cbor.ReadConfig = .{ .mode = .strict };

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
        .bytes = .string,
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
    pub const serde = .{ .bytes = .string };
};

pub const WireMsg = struct {
    id: [4]u8,
    effects: []const WireEffect,
    grid: []const []const u16,
    pair: [2]u16,
    first: ?WireEffect = null,
    pub const serde = .{ .deny_unknown_fields = true, .bytes = .string, .fields = .{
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

pub const chunk_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 256 } };

/// The value `input` reads as when it arrives in pieces cut at `cuts` (ascending offsets), from an arena.
pub fn readInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) !T {
    const cfg = comptime oneConfig(read_cfg);
    var decoder = zerde.resumable.Decoder(T, serde_cfg, cfg).init(.{}, arena);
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
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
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
    const cfg = comptime oneConfig(read_cfg);
    const value = zerde.cbor.parseSliceWith(T, arena, input, serde_cfg, cfg) catch |err| return .{ .err = err };
    return .{ .value = value };
}

pub fn chunkedOutcome(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, arena: std.mem.Allocator, input: []const u8, cuts: []const usize) Outcome(T) {
    const cfg = comptime oneConfig(read_cfg);
    const value = readInChunks(T, serde_cfg, cfg, arena, input, cuts) catch |err| return .{ .err = err };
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

pub fn writeJson(value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, value, serde_cfg, format_cfg);
    return out;
}

pub fn expectCborBytes(expected: []const u8, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var out = try writeCbor(value, serde_cfg, format_cfg);
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

pub fn expectJsonText(expected: []const u8, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    var out = try writeJson(value, serde_cfg, format_cfg);
    defer out.deinit();
    try std.testing.expectEqualStrings(expected, out.written());
}

pub fn cborRoundTrip(comptime T: type, value: T, comptime serde_cfg: anytype) !void {
    var out = try writeCbor(value, serde_cfg, .{});
    defer out.deinit();
    const decoded = try zerde.parseSliceWith(zerde.cbor, T, allocator, out.written(), serde_cfg, .{});
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualDeep(value, decoded);
}

pub fn expectCborError(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.cbor.parseSlice(T, allocator, input));
}

pub fn expectJsonError(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.json.parseSlice(T, allocator, input));
}

/// A struct that reads one known field and skips everything else.
pub const Probe = struct { a: ?u8 = null };

pub const Blob = struct { id: u8, data: zerde.ByteString };

pub const Shape = union(enum) {
    empty,
    circle: u32,
    rect: struct { w: u16, h: u16 },
    label: []const u8,
    blob: zerde.ByteString,

    pub const serde = .{ .rename_all = .snake_case, .bytes = .base64 };
};

pub const Name = struct { name: []const u8 };

pub const Real = struct { v: f64 };

pub fn nestedCbor(depth: usize, open: u8) ![]u8 {
    // A map whose unknown field "x" holds `depth` nested containers around a 0.
    const input = try allocator.alloc(u8, 3 + depth + 1);
    input[0] = 0xa1;
    input[1] = 0x61;
    input[2] = 'x';
    @memset(input[3 .. 3 + depth], open);
    input[3 + depth] = 0x00;
    return input;
}

pub const Keyed = struct {
    f: u8,
    e: u8,
    d: u8,
    c: u8,
    b: u8,
    a: u8,

    pub const serde = .{ .fields = .{
        .a = .{ .key = 1 },
        .b = .{ .key = -1 },
        .c = .{ .key = 24 },
        .d = .{ .key = 256 },
        .e = .{ .rename = "a" },
        .f = .{ .rename = "bb" },
    } };
};

pub const Op = union(enum) {
    ping,
    get: u32,
    put: struct { a: u8 },

    pub const serde = .{ .fields = .{
        .ping = .{ .key = 1 },
        .get = .{ .key = 2 },
        .put = .{ .key = 24 },
    } };
};

pub const Level = enum(u8) {
    low = 1,
    high = 9,
    pub const serde = .{ .enum_repr = .integer };
};

pub fn expectStrict(comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.cbor.parseSliceWith(T, allocator, input, .{}, strict));
}

pub fn FramedOf(comptime R: type) type {
    return struct { id: u8, meta: R, after: ?u8 = null };
}

pub const Framed = FramedOf(zerde.cbor.Raw);

pub const FramedJson = FramedOf(zerde.json.Raw);

pub fn WithExtrasOf(comptime R: type) type {
    return struct {
        id: u8,
        name: []const u8,
        rest: R,

        pub const serde = .{ .extras = "rest" };
    };
}

pub const WithExtras = WithExtrasOf(zerde.cbor.Raw);

pub const WithExtrasJson = WithExtrasOf(zerde.json.Raw);

/// An optional that is an empty or one-element array on the wire: `[]` or `[v]`.
pub fn Opt(comptime T: type) type {
    return struct {
        value: ?T = null,

        const Self = @This();

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!Self {
            _ = gpa;
            const begin = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            if (begin != .array_begin) return error.UnexpectedType;
            const first = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            switch (first) {
                .array_end => return .{ .value = null },
                .integer => |n| {
                    const end = (try reader.next()) orelse return error.UnexpectedEndOfInput;
                    if (end != .array_end) return error.LengthMismatch;
                    return .{ .value = std.math.cast(T, n) orelse return error.IntegerOverflow };
                },
                else => return error.UnexpectedType,
            }
        }

        pub fn zerdeEncode(self: Self, encoder: anytype) anyerror!void {
            try encoder.beginArray(if (self.value == null) 0 else 1);
            if (self.value) |v| try encoder.writeInt(v);
            try encoder.endArray();
        }
    };
}

/// A fixed-size id carried as one integer.
pub const Id = struct {
    n: u32,

    pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!Id {
        _ = gpa;
        const event = (try reader.next()) orelse return error.UnexpectedEndOfInput;
        return switch (event) {
            .integer => |n| .{ .n = std.math.cast(u32, n) orelse return error.IntegerOverflow },
            else => error.UnexpectedType,
        };
    }

    pub fn zerdeEncode(self: Id, encoder: anytype) anyerror!void {
        try encoder.writeInt(self.n);
    }
};

pub fn check(comptime ok: bool, comptime line: u32) void {
    if (!ok) @compileError(std.fmt.comptimePrint("reflection expectation failed at line {d}", .{line}));
}

/// The profile of a metadata map: text keys, values that are scalars or arrays of scalars, finite floats.
pub fn checkMetaCbor(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    var reader = try zerde.cbor.pullReader(gpa, bytes, .{});
    defer reader.deinit();
    if ((try reader.next()).? != .map_begin) return error.BadMeta;
    while (try reader.next()) |event| {
        switch (event) {
            .map_end => return,
            .text => {},
            else => return error.BadMeta,
        }
        const value = (try reader.next()).?;
        switch (value) {
            .float => |f| if (!std.math.isFinite(f)) return error.BadMeta,
            .array_begin => while (try reader.next()) |item| {
                switch (item) {
                    .array_end => break,
                    .array_begin, .map_begin => return error.BadMeta,
                    .float => |f| if (!std.math.isFinite(f)) return error.BadMeta,
                    else => {},
                }
            },
            .map_begin => return error.BadMeta,
            else => {},
        }
    }
}

pub fn checkMetaJson(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    var reader = try zerde.json.pullReader(gpa, bytes, .{});
    defer reader.deinit();
    if ((try reader.next()).? != .map_begin) return error.BadMeta;
    while (try reader.next()) |event| {
        if (event == .map_end) return;
        const value = (try reader.next()).?;
        switch (value) {
            .array_begin => while (try reader.next()) |item| {
                switch (item) {
                    .array_end => break,
                    .array_begin, .map_begin => return error.BadMeta,
                    else => {},
                }
            },
            .map_begin => return error.BadMeta,
            else => {},
        }
    }
}

pub const wire = zerde.wire;

/// A region that holds the input and the arena, so every span is an offset into it from its start.
pub const Region = struct {
    bytes: [65536]u8 align(16) = undefined,
    parts: [1][]const u8 = undefined,

    pub fn base(self: *Region) usize {
        return @intFromPtr(&self.bytes);
    }

    pub fn memory(self: *Region) wire.Memory {
        self.parts[0] = &self.bytes;
        return .{ .base = self.base(), .regions = &self.parts };
    }
};

/// `wire.toWire` of `value` that returns the wire value.
pub fn toWire(comptime T: type, value_allocator: std.mem.Allocator, memory: wire.Memory, value: T) !wire.Wire(T) {
    var out: wire.Wire(T) = undefined;
    try wire.toWire(T, value_allocator, memory, value, &out);
    return out;
}

/// `wire.decode` into what is left of `arena`, which advances past what the value takes, with the reader's scratch apart: for a
/// test that reads several values into one buffer, or whose sizes have no bound.
pub fn decodeArena(comptime Format: type, comptime T: type, arena: *std.heap.FixedBufferAllocator, base: usize, input: []const u8, comptime serde_cfg: anytype, comptime format_cfg: anytype) !wire.Wire(T) {
    var scratch: [64 * 1024]u8 align(16) = undefined;
    const decoded = try wire.decode(Format, T, arena.buffer[arena.end_index..], &scratch, base, input, serde_cfg, format_cfg);
    arena.end_index += decoded.used;
    return decoded.value;
}

/// Decodes `input` into buffers of exactly the sizes of `bound`, placed after the input, and says how much of the output it took.
pub fn decodeWithin(comptime Format: type, comptime T: type, comptime bound: wire.Sizes, input: []const u8, comptime format_cfg: anytype) !usize {
    return decodeWithinAs(Format, T, bound, input, .{}, format_cfg);
}

/// `decodeWithin` with a serde config for the read, such as the choice of `bytes`.
pub fn decodeWithinAs(comptime Format: type, comptime T: type, comptime bound: wire.Sizes, input: []const u8, comptime serde_cfg: anytype, comptime format_cfg: anytype) !usize {
    const region = try allocator.alignedAlloc(u8, .@"16", input.len + bound.total());
    defer allocator.free(region);
    @memcpy(region[0..input.len], input);
    const output = region[input.len..][0..bound.output];
    const scratch = region[input.len + bound.output ..];
    const decoded = try wire.decode(Format, T, output, scratch, @intFromPtr(region.ptr), region[0..input.len], serde_cfg, format_cfg);
    return decoded.used;
}

pub const RecTree = union(enum) {
    node: []const RecTree,
    leaf: u8,
};

pub fn longName(comptime length: usize, comptime fill: u8) []const u8 {
    const bytes: [length]u8 = @splat(fill);
    return &bytes;
}

/// What a resumable read gives of the encoding of `value` is what the whole-input strict read gives, which is `value`, for
/// the input cut at every offset, at every pair of offsets (a head and a string cut in two places), and in pieces of
/// every size from 1 to 17 bytes.
pub fn expectChunked(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, value: T) !void {
    const cfg = comptime oneConfig(read_cfg);
    const input = try deterministicBytes(T, serde_cfg, value);
    defer allocator.free(input);
    const whole = try zerde.cbor.parseSliceWith(T, allocator, input, serde_cfg, cfg);
    defer zerde.free(allocator, whole);
    try std.testing.expectEqualDeep(value, whole);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        _ = arena_state.reset(.retain_capacity);
        const got = try readInChunks(T, serde_cfg, cfg, arena, input, &.{cut});
        try std.testing.expectEqualDeep(whole, got);
        const again = try deterministicBytes(T, serde_cfg, got);
        defer allocator.free(again);
        try std.testing.expectEqualSlices(u8, input, again);
    }
    if (input.len <= 160) {
        for (0..input.len + 1) |first| {
            for (first..input.len + 1) |second| {
                _ = arena_state.reset(.retain_capacity);
                const got = try readInChunks(T, serde_cfg, cfg, arena, input, &.{ first, second });
                try std.testing.expectEqualDeep(whole, got);
            }
        }
    }
    var size: usize = 1;
    while (size <= 17) : (size += 1) {
        _ = arena_state.reset(.retain_capacity);
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(allocator);
        var at = size;
        while (at < input.len) : (at += size) try cuts.append(allocator, at);
        const got = try readInChunks(T, serde_cfg, cfg, arena, input, cuts.items);
        try std.testing.expectEqualDeep(whole, got);
    }
}

/// A resumable decode into the wire layout, in a region of exactly the resumable size, gives `expected` when the input is cut
/// at every offset; returns the bytes of the region it used.
pub fn expectWireChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: T) !usize {
    const sizes = comptime wire.sizes(.resumable, T, serde_cfg, read_cfg);
    try std.testing.expectEqual(@as(usize, 0), sizes.scratch);
    const input = try deterministicBytes(T, serde_cfg, expected);
    defer allocator.free(input);
    var region: Region = .{};
    var used: usize = 0;
    for (0..input.len + 1) |cut| {
        var decoder: wire.Resumable(T, serde_cfg, read_cfg) = .init(region.bytes[0..sizes.output], region.base());
        const early = try decoder.feed(input[0..cut]);
        try std.testing.expectEqual(cut == input.len, early);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expect(decoded.used <= sizes.output);
        used = decoded.used;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const back = try wire.fromWire(T, null, arena_state.allocator(), region.memory(), decoded.value);
        try std.testing.expectEqualDeep(expected, back);
    }
    return used;
}

/// `input` is refused with `expected` by the whole strict read and by the resumable read for the input cut at every offset.
pub fn expectRefusedInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: anyerror, input: []const u8) !void {
    const cfg = comptime oneConfig(read_cfg);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = wholeOutcome(T, serde_cfg, cfg, arena, input);
    if (whole != .err or whole.err != expected) {
        std.debug.print("whole read: {s}, expected {s}\n", .{ if (whole == .err) @errorName(whole.err) else "a value", @errorName(expected) });
        return error.TestUnexpectedResult;
    }
    for (0..input.len + 1) |cut| {
        const got = chunkedOutcome(T, serde_cfg, cfg, arena, input, &.{cut});
        if (got != .err or got.err != expected) {
            std.debug.print("cut {d}: chunks gave {s}, expected {s}\n", .{ cut, if (got == .err) @errorName(got.err) else "a value", @errorName(expected) });
            return error.TestUnexpectedResult;
        }
    }
}

pub const long_key_bytes: [300]u8 = @splat('k');

pub const long_key: []const u8 = &long_key_bytes;

/// What `fromWire` takes of an arena to rebuild `w` under the limits of `read`: its peak.
pub fn rebuildPeak(comptime T: type, comptime Format: type, comptime read: anytype, memory: wire.Memory, w: wire.Wire(T)) !usize {
    var bytes: [8192]u8 align(16) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    _ = try wire.fromWire(T, wire.Limited(Format, .{}, read), arena.allocator(), memory, w);
    return arena.end_index;
}

/// A validator that allocates `100` bytes and gives them back.
pub fn hungry(gpa: std.mem.Allocator, bytes: []const u8) anyerror!void {
    _ = bytes;
    const block = try gpa.alloc(u8, 100);
    gpa.free(block);
}

pub const ProfileText = struct {
    a: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

pub const ProfileInt = struct {
    a: u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .key = 1 } } };
};

pub const ProfileUnion = union(enum) {
    a: u8,
    b: u8,
    pub const serde = .{ .fields = .{ .b = .{ .key = 2 } } };
};

pub const ProfileLabels = zerde.SortedMap(u8);

pub const ProfileBoxed = struct {
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 32 } } };
};

pub const ProfileNull = struct { n: ?u8 = null };

pub const ProfileBool = struct { b: bool };

/// `given` as a `ReadConfig`. A literal config has a type of its own for each value, and the reader is compiled once for each.
pub fn oneConfig(comptime given: anytype) zerde.cbor.ReadConfig {
    if (@TypeOf(given) == zerde.cbor.ReadConfig) return given;
    var out: zerde.cbor.ReadConfig = .{};
    inline for (@typeInfo(@TypeOf(given)).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "limits")) {
            inline for (@typeInfo(@TypeOf(given.limits)).@"struct".field_names) |limit| @field(out.limits, limit) = @field(given.limits, limit);
        } else @field(out, name) = @field(given, name);
    }
    return out;
}

pub const lenient_and_strict = [_]zerde.cbor.Mode{ .lenient, .strict };

/// `input` reads with `read_cfg` as a `T` when `expected` is null, and is refused with `expected` otherwise.
pub fn expectProfile(comptime T: type, comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    const cfg = comptime oneConfig(read_cfg);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const got = zerde.cbor.parseSliceWith(T, arena_state.allocator(), input, .{}, cfg);
    if (expected) |err| {
        try std.testing.expectError(err, got);
    } else {
        _ = try got;
    }
}

/// The same for a dynamic `zerde.Value`, which reads a map key as text.
pub fn expectValueProfile(comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    const cfg = comptime oneConfig(read_cfg);
    const got = zerde.value.parseSliceWith(zerde.cbor, allocator, input, cfg);
    if (expected) |err| {
        try std.testing.expectError(err, got);
    } else {
        var read = try got;
        read.deinit(allocator);
    }
}

/// The same for the pull reader: the events of the item up to its end, or the error that stops them.
pub fn expectPullProfile(comptime read_cfg: anytype, expected: ?anyerror, input: []const u8) !void {
    const cfg = comptime oneConfig(read_cfg);
    var pull = try zerde.cbor.pullReader(allocator, input, cfg);
    defer pull.deinit();
    var refused: ?anyerror = null;
    while (pull.next() catch |err| blk: {
        refused = err;
        break :blk null;
    }) |_| {}
    try std.testing.expectEqual(expected, refused);
}

pub const ProfileBoxedInt = struct {
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .key = 1, .max_len = 32 } } };
};

pub fn expectAnyError(result: anytype) !void {
    if (result) |_| return error.TestUnexpectedResult else |_| {}
}

/// The testing allocator, but it never changes a block in place: whether that works depends on addresses, so two runs of one test
/// can make different numbers of allocations. `checkAllAllocationFailures` needs the same number, and in Zig 0.17.0 it does not
/// see to that itself.
pub const moving_allocator: std.mem.Allocator = .{ .ptr = allocator.ptr, .vtable = &.{
    .alloc = allocator.vtable.alloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = allocator.vtable.free,
} };

pub fn pieceRepeated(comptime piece: []const u8, count: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, piece.len * count);
    for (0..count) |i| @memcpy(bytes[i * piece.len ..][0..piece.len], piece);
    return bytes;
}

/// `value.serialize`, but for JSON, which has no default for the bytes that a `Value` can hold: a list of integers there.
pub fn writeValue(comptime Format: type, writer: *std.Io.Writer, value: zerde.Value) !void {
    if (Format == zerde.json) return zerde.value.serializeWith(allocator, Format, writer, value, .{ .bytes = .list });
    try zerde.value.serialize(Format, writer, value);
}

/// The document that `input` holds, as the compact JSON of its dynamic value.
pub fn expectDocument(comptime Format: type, input: []const u8, json: []const u8) !void {
    var value = zerde.value.parseSlice(Format, allocator, input) catch |err| {
        std.debug.print("refused with {s}: {f}\n", .{ @errorName(err), std.zig.fmtString(input) });
        return err;
    };
    defer value.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeValue(zerde.json, &out.writer, value);
    try std.testing.expectEqualStrings(json, out.written());
}

pub fn expectDocumentError(comptime Format: type, expected: anyerror, input: []const u8) !void {
    var value = zerde.value.parseSlice(Format, allocator, input) catch |err| {
        if (err != expected) std.debug.print("{s} for: {f}\n", .{ @errorName(err), std.zig.fmtString(input) });
        return std.testing.expectEqual(expected, err);
    };
    value.deinit(allocator);
    std.debug.print("accepted: {f}\n", .{std.zig.fmtString(input)});
    return error.TestExpectedError;
}

/// `json` as a value in `Format`, or the error of the write.
pub fn transcodeFromJson(comptime Format: type, json: []const u8, out: *std.Io.Writer) !void {
    var value = try zerde.value.parseSlice(zerde.json, allocator, json);
    defer value.deinit(allocator);
    try writeValue(Format, out, value);
}
