//! `wire.toWire`: a value written straight into the wire layout.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const wire = support.wire;
const cbor = zerde.cbor;
const json = zerde.json;
const ByteString = zerde.ByteString;
const SortedMap = zerde.SortedMap;

const Choice = union(enum) { word: []const u8, number: u64, none };

const Doc = struct {
    name: []const u8,
    blob: ByteString,
    numbers: []const u32,
    words: []const []const u8,
    item: cbor.Raw,
    labels: SortedMap([]const u8),
    choice: Choice,
    at: zerde.Timestamp,
    maybe: ?[]const u16,
};

const Buffer = struct {
    bytes: [8192]u8 align(16) = undefined,
    parts: [2][]const u8 = undefined,

    /// The caller's own data in the first half, and what `toWire` allocates in the second.
    fn memory(self: *Buffer) wire.Memory {
        self.parts = .{ self.bytes[0..4096], self.bytes[4160..] };
        return .{ .base = @intFromPtr(&self.bytes), .regions = &self.parts };
    }

    fn arena(self: *Buffer) std.heap.FixedBufferAllocator {
        return .init(self.bytes[4160..]);
    }
};

/// Where `part` of a value lies: in the caller's region, outside every region, or in the region only up to its middle.
const Where = enum { inside, outside, half };

/// The offset at which `part` of a half value starts, so that it runs past the end of the first region.
const straddle = 4096 - 2;

fn put(comptime T: type, buffer: *Buffer, used: *usize, where: Where, items: []const T) []const T {
    const bytes = std.mem.sliceAsBytes(items);
    const at = switch (where) {
        .outside => return items,
        .inside => std.mem.alignForward(usize, used.*, 8),
        .half => straddle,
    };
    @memcpy(buffer.bytes[at..][0..bytes.len], bytes);
    if (where == .inside) used.* = at + bytes.len;
    return @as([*]const T, @ptrCast(@alignCast(&buffer.bytes[at])))[0..items.len];
}

fn expectRoundTrip(value: Doc, buffer: *Buffer) !wire.Wire(Doc) {
    var arena = buffer.arena();
    var dest: wire.Wire(Doc) = undefined;
    try wire.toWire(Doc, arena.allocator(), buffer.memory(), value, &dest);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const back = try wire.fromWire(Doc, null, scratch.allocator(), buffer.memory(), dest);
    try std.testing.expectEqualDeep(value, back);
    return dest;
}

const outside_words = [_][]const u8{ "one", "two" };
const outside_labels = [_]SortedMap([]const u8).Entry{.{ .key = "key", .value = "label" }};
const outside: Doc = .{
    .name = "a name",
    .blob = .{ .bytes = "\x00\xff blob" },
    .numbers = &.{ 1, 2, 3 },
    .words = &outside_words,
    .item = .{ .bytes = "\x82\x01\x61x" },
    .labels = .{ .entries = &outside_labels },
    .choice = .{ .word = "chosen" },
    .at = .{ .nanoseconds = -1 },
    .maybe = &.{ 4, 5 },
};

test "what lies in a region is named where it is, and the rest is copied, also what lies half in one" {
    for ([_]Where{ .inside, .outside, .half }) |where| {
        var buffer: Buffer = .{};
        var used: usize = 0;
        var value = outside;
        value.name = put(u8, &buffer, &used, where, value.name);
        const dest = try expectRoundTrip(value, &buffer);
        try std.testing.expectEqual(where == .inside, dest.name.offset == @intFromPtr(value.name.ptr) -% @intFromPtr(&buffer.bytes));
        try std.testing.expectEqual(where != .inside, dest.name.offset >= 4096);

        value = outside;
        value.blob.bytes = put(u8, &buffer, &used, where, value.blob.bytes);
        const blob = try expectRoundTrip(value, &buffer);
        try std.testing.expectEqual(where != .inside, blob.blob.offset >= 4096);

        value = outside;
        value.item.bytes = put(u8, &buffer, &used, where, value.item.bytes);
        const item = try expectRoundTrip(value, &buffer);
        try std.testing.expectEqual(where != .inside, item.item.offset >= 4096);

        value = outside;
        value.numbers = put(u32, &buffer, &used, if (where == .half) .outside else where, value.numbers);
        const numbers = try expectRoundTrip(value, &buffer);
        try std.testing.expectEqual(where != .inside, numbers.numbers.offset >= 4096);
        try std.testing.expectEqual(@as(u32, 3), numbers.numbers.len);
    }
}

test "an allocator that no region holds is an error, and so is a span below the base" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var buffer: Buffer = .{};
    var dest: wire.Wire(Doc) = undefined;
    try std.testing.expectError(error.OffsetOutOfRange, wire.toWire(Doc, arena.allocator(), buffer.memory(), outside, &dest));
    // A list of structs is allocated even when everything it holds lies in a region.
    const Pair = struct { a: u8 };
    var list: wire.Wire([]const Pair) = undefined;
    try std.testing.expectError(error.OffsetOutOfRange, wire.toWire([]const Pair, arena.allocator(), buffer.memory(), &.{.{ .a = 1 }}, &list));
    var map: wire.Wire(SortedMap(u8)) = undefined;
    try std.testing.expectError(error.OffsetOutOfRange, wire.toWire(SortedMap(u8), arena.allocator(), buffer.memory(), .{ .entries = &.{.{ .key = "a", .value = 1 }} }, &map));
}

fn expectRefused(comptime T: type, expected: anyerror, value: T) !void {
    var buffer: Buffer = .{};
    var arena = buffer.arena();
    var dest: wire.Wire(T) = undefined;
    try std.testing.expectError(expected, wire.toWire(T, arena.allocator(), buffer.memory(), value, &dest));
}

fn expectWritten(comptime T: type, value: T) !void {
    var buffer: Buffer = .{};
    var arena = buffer.arena();
    var dest: wire.Wire(T) = undefined;
    try wire.toWire(T, arena.allocator(), buffer.memory(), value, &dest);
}

test "toWire refuses what the other writes refuse" {
    const Text = struct { t: []const u8 };
    try expectRefused(Text, error.InvalidUtf8, .{ .t = "\xff" });
    try expectRefused([]const []const u8, error.InvalidUtf8, &.{ "a", "\xc0" });
    try expectRefused(*const [1:0]u8, error.InvalidUtf8, "\x80");
    try expectWritten(ByteString, .{ .bytes = "\xff" });

    for ([_][]const u8{ "", "\x01\x02", "\x82\x01", "\x61\xff" }) |bytes| {
        try std.testing.expect(std.meta.isError(cbor.verifyStrict(bytes, true)));
        var buffer: Buffer = .{};
        var arena = buffer.arena();
        var dest: wire.Wire(cbor.Raw) = undefined;
        try std.testing.expect(std.meta.isError(wire.toWire(cbor.Raw, arena.allocator(), buffer.memory(), .{ .bytes = bytes }, &dest)));
    }
    // A lenient item, as a write takes it.
    try expectWritten(cbor.Raw, .{ .bytes = "\x9f\x01\xff" });
    try expectWritten(json.Raw, .{ .bytes = " [1, 2] " });
    try expectRefused(json.Raw, error.TrailingCharacters, .{ .bytes = "1 2" });
    try expectRefused(json.Raw, error.UnexpectedEndOfInput, .{ .bytes = "[1," });

    const Map = SortedMap(u8);
    try expectRefused(Map, error.NonDeterministicEncoding, .{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 2 } } });
    try expectRefused(Map, error.DuplicateField, .{ .entries = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } } });
    try expectRefused(Map, error.InvalidUtf8, .{ .entries = &.{.{ .key = "\xff", .value = 1 }} });

    // Bounds and a `check` are not applied.
    const Bounded = struct {
        t: []const u8,
        pub const serde = .{ .fields = .{ .t = .{ .max_len = 1 } } };
        pub fn check(_: @This()) !void {
            return error.Refused;
        }
    };
    try expectWritten(Bounded, .{ .t = "longer" });
}

test "an extras field without bytes holds no item, and one with bytes is checked as a Raw" {
    const Extras = struct {
        a: u8,
        rest: cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const Maybe = struct {
        a: u8,
        rest: ?cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    try expectWritten(Extras, .{ .a = 1, .rest = .{ .bytes = "" } });
    try expectWritten(Extras, .{ .a = 1, .rest = .{ .bytes = "\xa1\x61x\x01" } });
    try expectWritten(Maybe, .{ .a = 1, .rest = .{ .bytes = "" } });
    try expectWritten(Maybe, .{ .a = 1, .rest = null });
    try expectRefused(Extras, error.UnexpectedEndOfInput, .{ .a = 1, .rest = .{ .bytes = "\xa1" } });
    try expectRefused(Maybe, error.UnexpectedEndOfInput, .{ .a = 1, .rest = .{ .bytes = "\xa1" } });
}

/// `Inner` below 63 unions and their lists, and one union more: 127 containers around it.
fn Chain(comptime Inner: type) type {
    return union(enum) {
        next: []const @This(),
        end: Inner,

        fn below(comptime inner: Inner) @This() {
            var value: @This() = .{ .end = inner };
            for (0..63) |_| {
                const held = value;
                value = .{ .next = &.{held} };
            }
            return value;
        }
    };
}

/// The deepest value of `Inner`, a kind that opens one container, is written, and one container around it is one too many.
fn expectDepth(comptime Inner: type, comptime inner: Inner) !void {
    @setEvalBranchQuota(10_000);
    const value = comptime Chain(Inner).below(inner);
    var bytes: [65536]u8 align(16) = undefined;
    const memory: wire.Memory = .{ .base = @intFromPtr(&bytes), .regions = &.{&bytes} };
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    var dest: wire.Wire(Chain(Inner)) = undefined;
    try wire.toWire(Chain(Inner), arena.allocator(), memory, value, &dest);
    const Outer = struct { x: Chain(Inner) };
    var wrapped: wire.Wire(Outer) = undefined;
    try std.testing.expectError(error.WireNestingTooDeep, wire.toWire(Outer, arena.allocator(), memory, .{ .x = value }, &wrapped));
}

test "toWire takes 128 open containers of every kind and no more" {
    try expectDepth([]const u16, &.{1});
    try expectDepth([]const Choice, &.{.none});
    try expectDepth([1]u16, .{1});
    try expectDepth(struct { a: u8 }, .{ .a = 1 });
    try expectDepth(SortedMap(u8), .{ .entries = &.{} });
    try expectDepth(Choice, .{ .number = 1 });
    // An untagged union opens no level of its own: 99 lists inside one another, each in a union, are 99 containers.
    const Nest = union(enum) {
        number: u8,
        list: []const @This(),
        pub const serde = .{ .union_repr = .untagged };
    };
    var nest: [100]Nest = undefined;
    nest[0] = .{ .number = 1 };
    for (nest[1..], nest[0..99]) |*outer, *inner| outer.* = .{ .list = inner[0..1] };
    try expectWritten(Nest, nest[99]);

    // A Raw item counts the containers around it.
    const Held = struct { raw: cbor.Raw };
    const deep = &(@as([128]u8, @splat(0x81)) ++ "\x01".*);
    try expectWritten(Held, .{ .raw = .{ .bytes = deep[1..] } });
    try expectRefused(Held, error.CborNestingTooDeep, .{ .raw = .{ .bytes = deep } });
    const HeldText = struct { raw: json.Raw };
    const text = &(@as([128]u8, @splat('[')) ++ @as([128]u8, @splat(']')));
    try expectWritten(HeldText, .{ .raw = .{ .bytes = text[1 .. text.len - 1] } });
    try expectRefused(HeldText, error.JsonNestingTooDeep, .{ .raw = .{ .bytes = text } });
}

/// A resumable read with `read` accepts the strict frame of `value`, and `toWire` of `value`, none of which lies in a region,
/// fits an allocator of exactly the resumable size of `read`.
fn expectFits(comptime T: type, comptime read: anytype, value: T) !void {
    const sizes = comptime wire.sizes(.resumable, T, .{}, read);
    const frame = try support.deterministicBytes(T, .{}, value);
    defer allocator.free(frame);
    var output: [sizes.output]u8 align(16) = undefined;
    var decoder: wire.Resumable(T, .{}, read) = .init(&output, @intFromPtr(&output));
    _ = try decoder.feed(frame);
    _ = try decoder.finish();

    const memory: wire.Memory = .{ .base = @intFromPtr(&output), .regions = &.{&output} };
    var arena = std.heap.FixedBufferAllocator.init(&output);
    var dest: wire.Wire(T) = undefined;
    try wire.toWire(T, arena.allocator(), memory, value, &dest);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    try std.testing.expectEqualDeep(value, try wire.fromWire(T, null, scratch.allocator(), memory, dest));
}

const Entry = struct {
    name: []const u8,
    data: ByteString,
    numbers: []const u64,
    raw: cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .numbers = .{ .max_len = 3 } } };
};

const Entries = struct {
    entries: []const Entry,
    labels: SortedMap([]const u8),
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .entries = .{ .max_len = 2 }, .labels = .{ .max_len = 2 } } };
};

const Words = struct {
    words: []const []const u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Texts = struct {
    a: []const u8,
    b: []const u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Tree = union(enum) {
    node: []const Tree,
    leaf: []const u8,
};

test "the largest value that each limit allows, with nothing of it in a region, fits the resumable size" {
    const word: [64]u8 = @splat('w');
    const numbers: [3]u64 = @splat(std.math.maxInt(u64));
    const raw: cbor.Raw = .{ .bytes = "\x78\x3e" ++ @as([62]u8, @splat('r')) };
    const entry: Entry = .{ .name = &word, .data = .{ .bytes = &word }, .numbers = &numbers, .raw = raw };
    // max_string_len, under the bounds of the type.
    try expectFits(Entries, zerde.cbor.ReadConfig{ .mode = cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 64 } }, .{
        .entries = &.{ entry, entry },
        .labels = .{ .entries = &.{ .{ .key = word[0..63], .value = &word }, .{ .key = &word, .value = &word } } },
    });
    // max_items: the map, its key and the array are three of the eleven.
    const eight: [8][]const u8 = @splat(&word);
    try expectFits(Words, zerde.cbor.ReadConfig{ .mode = cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 11 } }, .{ .words = &eight });
    // max_input_bytes, under a max_string_len that no input reaches: the frame is 200 bytes.
    const long: [190]u8 = @splat('t');
    try expectFits(Texts, zerde.cbor.ReadConfig{ .mode = cbor.Mode.strict, .limits = .{ .max_string_len = 100_000, .max_input_bytes = 200 } }, .{ .a = &long, .b = long[0..1] });
    // max_depth: a tree of as many open containers as the read allows.
    const leaf: Tree = .{ .leaf = &word };
    const low: Tree = .{ .node = &.{ leaf, leaf } };
    try expectFits(Tree, zerde.cbor.ReadConfig{ .mode = cbor.Mode.strict, .limits = .{ .max_depth = 5, .max_string_len = 64, .max_items = 64 } }, .{ .node = &.{ low, low } });
}

test "toWire zeroes the padding of a sorted map's entries" {
    var bytes: [256]u8 align(16) = @splat(0xaa);
    const memory: wire.Memory = .{ .base = @intFromPtr(&bytes), .regions = &.{&bytes} };
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    var dest: wire.Wire(SortedMap(u8)) = undefined;
    try wire.toWire(SortedMap(u8), arena.allocator(), memory, .{ .entries = &.{.{ .key = "a", .value = 7 }} }, &dest);
    const entries = try memory.listOf(wire.Wire(SortedMap(u8).Entry), dest.entries);
    const padding = std.mem.sliceAsBytes(entries)[@sizeOf(wire.Span) + 1 ..];
    try std.testing.expect(padding.len > 0);
    for (padding) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "a Hooked field without a wire_memory is refused, also when its value has no span" {
    const Holder = struct { inner: wire.Hooked(struct { a: u8 }) };
    inline for (.{ .{ zerde.cbor, "\xa1\x65inner\xa1\x61a\x03" }, .{ zerde.json, "{\"inner\":{\"a\":3}}" } }) |case| {
        const deserialize = switch (case[0]) {
            zerde.cbor => zerde.cbor.sliceDeserializer,
            else => zerde.json.sliceDeserializer,
        };
        var d = try deserialize(allocator, case[1], .{});
        defer d.deinit(allocator);
        try std.testing.expectError(error.OffsetOutOfRange, zerde.typed.deserialize(Holder, allocator, &d, .{}));
    }
}

test "toWire checks the extras as the write of their format does, and the layout then holds what a read takes" {
    const Extras = struct {
        a: u8,
        rest: cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const Text = struct {
        a: u8,
        rest: ?json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const cases = [_]struct { bytes: []const u8, expected: anyerror }{
        .{ .bytes = "\x01", .expected = error.UnexpectedType },
        .{ .bytes = "\xa1\x61a\x01", .expected = error.DuplicateField },
        .{ .bytes = "\xa1\x01\x01", .expected = error.UnexpectedType },
        .{ .bytes = "\xa1\x78\x01x\x01", .expected = error.NonDeterministicEncoding },
    };
    for (cases) |case| {
        const value: Extras = .{ .a = 1, .rest = .{ .bytes = case.bytes } };
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.testing.expectError(case.expected, zerde.serialize(cbor, &out.writer, value));
        try expectRefused(Extras, case.expected, value);
    }
    for ([_]struct { bytes: []const u8, expected: anyerror }{
        .{ .bytes = "1", .expected = error.UnexpectedToken },
        .{ .bytes = "{\"a\":2}", .expected = error.DuplicateField },
    }) |case| {
        const value: Text = .{ .a = 1, .rest = .{ .bytes = case.bytes } };
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.testing.expectError(case.expected, zerde.serialize(json, &out.writer, value));
        try expectRefused(Text, case.expected, value);
    }
    try expectWritten(Text, .{ .a = 1, .rest = .{ .bytes = "{\"x\":[1]}" } });
    try expectWritten(Text, .{ .a = 1, .rest = null });
    // An optional without bytes holds no item: it is absent in the layout.
    var bytes: [64]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    var dest: wire.Wire(Text) = undefined;
    try wire.toWire(Text, arena.allocator(), .{ .base = @intFromPtr(&bytes), .regions = &.{&bytes} }, .{ .a = 1, .rest = .{ .bytes = "" } }, &dest);
    try std.testing.expectEqual(@as(u8, 0), dest.rest.present);
}

test "the extras of a struct add no container to it" {
    const Extras = struct {
        rest: cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const Text = struct {
        rest: json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    // 63 unions and lists and one union around the struct: it is container 128.
    try expectExtrasDepth(Extras, .{ .rest = .{ .bytes = "\xa1\x61x\x01" } }, .{ .rest = .{ .bytes = "\xa1\x61x\x81\x01" } }, error.CborNestingTooDeep);
    try expectExtrasDepth(Text, .{ .rest = .{ .bytes = "{\"x\":1}" } }, .{ .rest = .{ .bytes = "{\"x\":[1]}" } }, error.JsonNestingTooDeep);
}

/// `flat` as the deepest container is written, and `deeper`, whose extras hold one more, is not.
fn expectExtrasDepth(comptime T: type, comptime flat: T, comptime deeper: T, expected: anyerror) !void {
    @setEvalBranchQuota(10_000);
    var bytes: [65536]u8 align(16) = undefined;
    const memory: wire.Memory = .{ .base = @intFromPtr(&bytes), .regions = &.{&bytes} };
    var arena = std.heap.FixedBufferAllocator.init(&bytes);
    var dest: wire.Wire(Chain(T)) = undefined;
    try wire.toWire(Chain(T), arena.allocator(), memory, comptime Chain(T).below(flat), &dest);
    try std.testing.expectError(expected, wire.toWire(Chain(T), arena.allocator(), memory, comptime Chain(T).below(deeper), &dest));
}

test "a typed read takes a default that no write takes, which a wire read refuses to compile" {
    const Defaults = struct {
        a: u8,
        item: cbor.Raw = .{ .bytes = "" },
        text: []const u8 = "\xff",
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const read = try zerde.parseSlice(cbor, Defaults, arena.allocator(), "\xa1\x61a\x01");
    try std.testing.expectEqualStrings("", read.item.bytes);
    try std.testing.expectEqualStrings("\xff", read.text);
}

const Branches = struct {
    l: []const Branches,
    r: []const Branches,
    pub const serde = .{ .deny_unknown_fields = true };
};

const Syntax = union(enum) {
    leaf: []const u8,
    all: []const Syntax,
    any: []const Syntax,
    row: Row,
    cell: Cell,

    const Row = struct {
        of: []const Syntax,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Cell = struct {
        of: []const Syntax,
        pub const serde = .{ .deny_unknown_fields = true };
    };
};

test "a type that recurses through more than one member is read, also resumably" {
    const strict: zerde.cbor.ReadConfig = .{ .mode = cbor.Mode.strict };
    // The input and the output of a decode lie in one region, which the spans are offsets into.
    var memory: [2048]u8 align(16) = undefined;
    const base = @intFromPtr(&memory);
    const output = memory[0..512];
    const scratch = memory[512..1024];
    // {l: [], r: [{l: [], r: []}]}
    const branches_item = "\xa2\x61l\x80\x61r\x81\xa2\x61l\x80\x61r\x80";
    const branches = memory[1024..][0..branches_item.len];
    branches.* = branches_item.*;
    const tree = try wire.decode(cbor, Branches, output, scratch, base, branches, .{}, strict);
    try std.testing.expectEqual(1, tree.value.r.len);
    // {all: [{row: {of: [{leaf: "x"}]}}]}
    const syntax_item = "\xa1\x63all\x81\xa1\x63row\xa1\x62of\x81\xa1\x64leaf\x61x";
    const syntax = memory[1100..][0..syntax_item.len];
    syntax.* = syntax_item.*;
    const node = try wire.decode(cbor, Syntax, output, scratch, base, syntax, .{}, strict);
    try std.testing.expectEqual(1, node.value.payload.all.len);
    inline for (.{ wire.Resumable(Branches, .{}, strict), wire.StreamResumable(Branches, .{}, strict) }) |Reading| {
        var reading: Reading = .init(output, base);
        try std.testing.expect(try reading.feed(branches));
        try std.testing.expectEqual(1, (try reading.finish()).value.r.len);
    }
    var streamed: wire.StreamResumable(Syntax, .{}, strict) = .init(output, base);
    try std.testing.expect(try streamed.feed(syntax));
    _ = try streamed.finish();
}
