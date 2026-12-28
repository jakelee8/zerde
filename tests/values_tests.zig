//! What a write accepts reads back, for typed and for dynamic values.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const longName = support.longName;
const moving_allocator = support.moving_allocator;
const pieceRepeated = support.pieceRepeated;
const expectDocument = support.expectDocument;
const transcodeFromJson = support.transcodeFromJson;

// ---- what a write accepts reads back: nesting, repeated keys, float-zero keys, out of memory --------------------------------

/// `depth` one-element arrays around a 0, in JSON text and in CBOR.
fn jsonArrays(arena: std.mem.Allocator, depth: usize) ![]u8 {
    const out = try arena.alloc(u8, 2 * depth + 1);
    @memset(out[0..depth], '[');
    out[depth] = '0';
    @memset(out[depth + 1 ..], ']');
    return out;
}

fn cborArrays(arena: std.mem.Allocator, depth: usize) ![]u8 {
    const out = try arena.alloc(u8, depth + 1);
    @memset(out[0..depth], 0x81);
    out[depth] = 0x00;
    return out;
}

/// The write of `value` by `serializeWith`, in `arena`, read back whole by the format's own reader.
fn writeAndReadBack(comptime Format: type, arena: std.mem.Allocator, value: anytype, comptime format_cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    try zerde.serializeWith(Format, &out.writer, value, .{}, format_cfg);
    _ = try Format.parseSlice(Format.Raw, arena, out.written());
}

fn writeInFills(comptime Format: type, value: anytype) !void {
    var writer = zerde.resumable.Writer(Format, @TypeOf(value), .{}, .{}).init();
    var window: [4096]u8 = undefined;
    while (!(try writer.fill(value, &window)).done) {}
}

test "a pull reader skip at the end of a container is an error" {
    var json = try zerde.json.pullReader(allocator, "[[],7,8]", .{});
    defer json.deinit();
    _ = try json.next();
    _ = try json.next();
    try std.testing.expectError(error.UnexpectedType, json.skip());

    var cbor = try zerde.cbor.pullReader(allocator, "\x80", .{});
    defer cbor.deinit();
    _ = try cbor.next();
    try std.testing.expectError(error.UnexpectedType, cbor.skip());
}

test "a written Raw nests no deeper than 128 with the containers around it" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Json = struct { r: zerde.json.Raw };
    const Cbor = struct { r: zerde.cbor.Raw };
    const fits_json = Json{ .r = .{ .bytes = try jsonArrays(arena, 127) } };
    const deep_json = Json{ .r = .{ .bytes = try jsonArrays(arena, 128) } };
    const fits_cbor = Cbor{ .r = .{ .bytes = try cborArrays(arena, 127) } };
    const deep_cbor = Cbor{ .r = .{ .bytes = try cborArrays(arena, 128) } };
    var out: std.Io.Writer.Allocating = .init(arena);

    inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
        try writeAndReadBack(zerde.json, arena, fits_json, cfg);
        try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, deep_json, .{}, cfg));
    }
    try zerde.json.serializeCanonical(arena, &out.writer, fits_json, .{}, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, deep_json, .{}, .{}));
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        try writeAndReadBack(zerde.cbor, arena, fits_cbor, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, deep_cbor, .{}, cfg));
    }

    try writeInFills(zerde.json, fits_json);
    try writeInFills(zerde.cbor, fits_cbor);
    try std.testing.expectError(error.JsonNestingTooDeep, writeInFills(zerde.json, deep_json));
    try std.testing.expectError(error.CborNestingTooDeep, writeInFills(zerde.cbor, deep_cbor));

    var skeleton: [256]u8 = undefined;
    var refs: [1]zerde.gather.Ref = undefined;
    _ = try zerde.gather.encode(Cbor, &skeleton, &refs, @intFromPtr(fits_cbor.r.bytes.ptr), 1, fits_cbor, .{}, .{});
    try std.testing.expectError(error.CborNestingTooDeep, zerde.gather.encode(Cbor, &skeleton, &refs, @intFromPtr(deep_cbor.r.bytes.ptr), 1, deep_cbor, .{}, .{}));
}

test "written extras nest no deeper than 128 with the structs around them" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Json = struct {
        inner: struct {
            rest: zerde.json.Raw,
            pub const serde = .{ .extras = "rest" };
        },
    };
    const Cbor = struct {
        inner: struct {
            rest: zerde.cbor.Raw,
            pub const serde = .{ .extras = "rest" };
        },
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    // Two structs are open around the value of the member `x`.
    for ([_]usize{ 126, 127 }) |depth| {
        const json: Json = .{ .inner = .{ .rest = .{ .bytes = try std.mem.concat(arena, u8, &.{ "{\"x\":", try jsonArrays(arena, depth), "}" }) } } };
        const cbor: Cbor = .{ .inner = .{ .rest = .{ .bytes = try std.mem.concat(arena, u8, &.{ "\xa1\x61x", try cborArrays(arena, depth) }) } } };
        if (depth == 126) {
            try writeAndReadBack(zerde.json, arena, json, .{});
            try writeAndReadBack(zerde.json, arena, json, .{ .canonical = true });
            try zerde.json.serializeCanonical(arena, &out.writer, json, .{}, .{});
            try writeAndReadBack(zerde.cbor, arena, cbor, .{});
            try writeAndReadBack(zerde.cbor, arena, cbor, .{ .deterministic = true });
        } else {
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, json, .{}, .{}));
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, json, .{}, .{ .canonical = true }));
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, json, .{}, .{}));
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, cbor, .{}, .{}));
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, cbor, .{}, .{ .deterministic = true }));
        }
    }
}

test "a typed CBOR write refuses the 129th container" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Maps alone, then arrays between the maps.
    const Node = struct {
        next: ?*const @This() = null,
    };
    const Tree = struct { items: []const @This() };
    var linked: Node = .{};
    for (1..128) |_| {
        const next = try arena.create(Node);
        next.* = linked;
        linked = .{ .next = next };
    }
    var tree: Tree = .{ .items = &.{} };
    for (1..64) |_| {
        const items = try arena.alloc(Tree, 1);
        items[0] = tree;
        tree = .{ .items = items };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        try writeAndReadBack(zerde.cbor, arena, linked, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, Node{ .next = &linked }, .{}, cfg));
        try writeAndReadBack(zerde.cbor, arena, tree, cfg);
        try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, @as([]const Tree, &.{tree}), .{}, cfg));
    }
}

/// A hook that writes `arrays` one-element arrays around a 0, or around `raw` when it has one.
const HookNest = struct {
    arrays: usize,
    raw: ?[]const u8 = null,

    pub fn zerdeEncode(self: HookNest, encoder: anytype) anyerror!void {
        for (0..self.arrays) |_| try encoder.beginArray(1);
        if (self.raw) |bytes| try encoder.writeRaw(bytes) else try encoder.writeInt(0);
        for (0..self.arrays) |_| try encoder.endArray();
    }
};

test "a hook's containers and Raw count the containers around the hook" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Holder = struct { h: HookNest };
    var out: std.Io.Writer.Allocating = .init(arena);
    // The struct is one container, so the hook has 127 left, its own and its Raw's together.
    const fits_json = [_]Holder{ .{ .h = .{ .arrays = 127 } }, .{ .h = .{ .arrays = 1, .raw = try jsonArrays(arena, 126) } } };
    const deep_json = [_]Holder{ .{ .h = .{ .arrays = 128 } }, .{ .h = .{ .arrays = 1, .raw = try jsonArrays(arena, 127) } } };
    for (fits_json, deep_json) |fits, deep| {
        inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
            try writeAndReadBack(zerde.json, arena, fits, cfg);
            try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, deep, .{}, cfg));
        }
        try zerde.json.serializeCanonical(arena, &out.writer, fits, .{}, .{});
        try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.serializeCanonical(arena, &out.writer, deep, .{}, .{}));
    }
    const fits_cbor = [_]Holder{ .{ .h = .{ .arrays = 127 } }, .{ .h = .{ .arrays = 1, .raw = try cborArrays(arena, 126) } } };
    const deep_cbor = [_]Holder{ .{ .h = .{ .arrays = 128 } }, .{ .h = .{ .arrays = 1, .raw = try cborArrays(arena, 127) } } };
    for (fits_cbor, deep_cbor) |fits, deep| {
        inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
            try writeAndReadBack(zerde.cbor, arena, fits, cfg);
            try std.testing.expectError(error.CborNestingTooDeep, zerde.serializeWith(zerde.cbor, &out.writer, deep, .{}, cfg));
        }
    }
}

test "a value writer's writeRaw counts the containers the writer has open" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    inline for (.{ .{}, .{ .canonical = true } }) |cfg| {
        var writer = zerde.json.valueWriter(arena, &out.writer, cfg);
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeRaw(try jsonArrays(arena, 127));
        try std.testing.expectError(error.JsonNestingTooDeep, writer.writeRaw(try jsonArrays(arena, 128)));
    }
    inline for (.{ .{}, .{ .deterministic = true } }) |cfg| {
        var writer = zerde.cbor.valueWriter(arena, &out.writer, cfg);
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeRaw(try cborArrays(arena, 127));
        try std.testing.expectError(error.CborNestingTooDeep, writer.writeRaw(try cborArrays(arena, 128)));
    }
}

test "a JSON value writer refuses a repeated key and keeps the order it was given" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    try writer.beginMap();
    for ([_][]const u8{ "bb", "c", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try writer.endMap();
    try std.testing.expectEqualStrings("{\"bb\":null,\"c\":null,\"a\":null}", out.written());
    // The two `a` are not neighbours as written.
    try writer.beginMap();
    for ([_][]const u8{ "a", "b", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try std.testing.expectError(error.DuplicateField, writer.endMap());
}

test "a deterministic CBOR write takes no float-zero key a strict read refuses" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const composite = "\x81\xf9\x00\x00";
    {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
        defer writer.deinit();
        try writer.beginMap();
        try writer.writeFloat(0.0);
        try writer.writeInt(1);
        try writer.writeFloat(-0.0);
        try writer.writeInt(2);
        try std.testing.expectError(error.DuplicateField, writer.endMap());
    }
    {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = true });
        defer writer.deinit();
        try writer.beginMap();
        try writer.writeRaw(composite);
        try writer.writeInt(1);
        try std.testing.expectError(error.NonDeterministicEncoding, writer.endMap());
    }
    var serializer = zerde.cbor.serializer(&out.writer, .{ .deterministic = true });
    var encoder = serializer.encoder();
    try encoder.beginMap(2);
    try encoder.writeFloat(0.0);
    try encoder.writeInt(1);
    try std.testing.expectError(error.DuplicateField, encoder.writeFloat(-0.0));
    encoder = serializer.encoder();
    try encoder.beginMap(1);
    try std.testing.expectError(error.NonDeterministicEncoding, encoder.writeRaw(composite));

    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.canonicalize(allocator, "\xa1" ++ composite ++ "\x01"));
    // One map, one zero of either sign: a key like any other.
    const one = try zerde.cbor.canonicalize(allocator, "\xa1\xf9\x80\x00\x01");
    defer allocator.free(one);
    try zerde.cbor.verifyStrict(one, true);
}

test "canonicalizeInto takes a scratch too small to align" {
    var backing: [8]u8 align(4) = undefined;
    var dst: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\x01", try zerde.cbor.canonicalizeInto(&dst, backing[1..2], "\x01"));
    try std.testing.expectError(error.OutOfMemory, zerde.cbor.canonicalizeInto(&dst, backing[1..2], "\xa1\x01\x02"));
}

test "CBOR writes refuse an integer below what the head holds" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    try std.testing.expectError(error.CborIntegerOutOfRange, writer.writeInt(std.math.minInt(i128)));
    try writer.writeInt(-(1 << 64));
    try std.testing.expectEqualStrings("\x3b\xff\xff\xff\xff\xff\xff\xff\xff", out.written());
}

fn canonicalizeAndFree(gpa: std.mem.Allocator, text: []const u8) !void {
    gpa.free(try zerde.json.canonicalize(gpa, text));
}

fn readExtrasAndFree(gpa: std.mem.Allocator, text: []const u8) !void {
    const Value = struct {
        rest: zerde.json.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    const value = try zerde.parseSlice(zerde.json, Value, gpa, text);
    zerde.free(gpa, value);
}

test "a JSON write into its own memory reports that it ran out as OutOfMemory" {
    const text = "{\"a\":[{\"b\":\"" ++ &@as([300]u8, @splat('x')) ++ "\"}],\"c\":1.5}";
    try std.testing.checkAllAllocationFailures(moving_allocator, canonicalizeAndFree, .{@as([]const u8, text)});
    try std.testing.checkAllAllocationFailures(moving_allocator, readExtrasAndFree, .{@as([]const u8, text)});
}

test "a JSON write refuses a Raw closed by the wrong bracket" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    for ([_][]const u8{ "[1}", "{\"a\":1]", "[{\"a\":[]]]" }) |text| {
        try std.testing.expectError(error.UnexpectedToken, writer.writeRaw(text));
    }
    try std.testing.expectEqualStrings("", out.written());
}

fn writeHookMap(gpa: std.mem.Allocator) !void {
    const Map = struct {
        pub fn zerdeEncode(_: @This(), encoder: anytype) anyerror!void {
            try encoder.beginMap(1);
            try encoder.writeText("k");
            try encoder.beginArray(1);
            try encoder.writeText(&@as([300]u8, @splat('x')));
            try encoder.endArray();
            try encoder.endMap();
        }
    };
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try zerde.json.serializeCanonical(gpa, &out, Map{}, .{}, .{});
}

fn writeValues(comptime Format: type, gpa: std.mem.Allocator) !void {
    var buffer: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var writer = Format.valueWriter(gpa, &out, if (Format == zerde.json) .{ .bytes = .string } else .{});
    defer writer.deinit();
    const text: [300]u8 = @splat('x');
    try writer.beginArray();
    try writer.beginMap();
    for ([_][]const u8{ "a", "b", "c" }) |key| {
        try writer.writeText(key);
        try writer.beginArray();
        try writer.writeNull();
        try writer.writeBool(true);
        try writer.writeInt(1 << 40);
        try writer.writeFloat(1.5);
        try writer.writeText(&text);
        try writer.writeBytes(&text);
        try writer.writeRaw(if (Format == zerde.cbor) "\x81\x00" else "[0]");
        try writer.endArray();
    }
    try writer.endMap();
    try writer.endArray();
    try writer.finish();
}

test "a value writer that cannot grow its buffers reports OutOfMemory" {
    try std.testing.checkAllAllocationFailures(moving_allocator, writeHookMap, .{});
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const Write = struct {
            fn run(gpa: std.mem.Allocator) !void {
                try writeValues(Format, gpa);
            }
        };
        try std.testing.checkAllAllocationFailures(moving_allocator, Write.run, .{});
    }
}

test "a CBOR value writer refuses a repeated key in any spelling when it keeps the order" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_][2][]const u8{ .{ "\x61a", "\x61a" }, .{ "\x61a", "\x78\x01a" }, .{ "\x81\x01", "\x9f\x01\xff" } }) |keys| {
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{});
        defer writer.deinit();
        try writer.beginMap();
        for (keys) |key| {
            try writer.writeRaw(key);
            try writer.writeNull();
        }
        try std.testing.expectError(error.DuplicateField, writer.endMap());
    }
    var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer writer.deinit();
    try writer.beginMap();
    for ([_][]const u8{ "\xff", "a" }) |key| {
        try writer.writeText(key);
        try writer.writeNull();
    }
    try writer.endMap();
    try std.testing.expectEqualStrings("\xa2\x61\xff\xf6\x61a\xf6", out.written());
}

test "a CBOR write refuses extras that a read would not take back" {
    const Value = struct {
        b: u8 = 1,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest" };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.UnexpectedType, "\xa1\x01\x02" },
        .{ error.UnexpectedType, "\xa1\x41b\x02" },
        .{ error.UnexpectedType, "\xa1\xd9\xd9\xf7\x61b\x02" },
        .{ error.NonDeterministicEncoding, "\xa1\x78\x01b\x02" },
        .{ error.NonDeterministicEncoding, "\xa1\x7f\x61b\xff\x02" },
    };
    for (cases) |case| {
        try std.testing.expectError(case[0], zerde.serializeWith(zerde.cbor, &out.writer, Value{ .rest = .{ .bytes = case[1] } }, .{}, .{}));
    }
    // Merged in key order, `b` out of place would pass the declared `b` and be written beside it.
    const Merged = struct {
        a: u8 = 1,
        c: u8 = 1,
        rest: zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest", .field_order = .encoded_key };
    };
    const unsorted: Merged = .{ .rest = .{ .bytes = "\xa2\x61b\x02\x61a\x02" } };
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, unsorted, .{}, .{}));
}

// ---- A dynamic value is written whole or refused -------------------------------------------------------------------------------------

fn expectTranscodeError(comptime Format: type, expected: anyerror, json: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(expected, transcodeFromJson(Format, json, &out.writer));
}

/// `json` as a value is written as the TOML document `text`, which reads back as the same value.
fn expectTomlText(json: []const u8, text: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try transcodeFromJson(zerde.toml, json, &out.writer);
    try std.testing.expectEqualStrings(text, out.written());
    try expectDocument(zerde.toml, text, json);
}

test "an enum in a list has the form that the type or the call asks for, in every format" {
    const Color = enum { red, blue };
    const Level = enum(u8) {
        low = 1,
        high = 7,
        pub const serde = .{ .enum_repr = .integer };
    };
    const T = struct { one: Color, list: []const Color, lists: []const []const Color, levels: [2]Level, some: []const ?Level };
    const value: T = .{ .one = .blue, .list = &.{ .red, .blue }, .lists = &.{ &.{.blue}, &.{} }, .levels = .{ .low, .high }, .some = &.{.high} };
    inline for (.{ .{ .enum_repr = .integer }, .{} }) |cfg| {
        inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack, zerde.bin }) |Format| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.serializeWith(Format, &out.writer, value, cfg, .{});
            const back = zerde.parseSliceWith(Format, T, allocator, out.written(), cfg, .{}) catch |err| {
                std.debug.print("{s}: {s} for {f}\n", .{ @typeName(Format), @errorName(err), std.zig.fmtString(out.written()) });
                return err;
            };
            defer zerde.free(allocator, back);
            try std.testing.expectEqualDeep(value, back);
        }
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.yaml, &out.writer, value, .{ .enum_repr = .integer }, .{});
    try zerde.serialize(zerde.toml, &out.writer, value);
    try std.testing.expectEqualStrings(
        \\one: 1
        \\list: [ 0, 1 ]
        \\lists: [ [ 1 ], [] ]
        \\levels: [ 1, 7 ]
        \\some: [ 7 ]one = "blue"
        \\list = ["red", "blue"]
        \\lists = [["blue"], []]
        \\levels = [1, 7]
        \\some = [7]
        \\
    , out.written());
}

test "a TOML write of a dynamic value uses an inline table where a table has no other form" {
    try expectTomlText("{\"b\":[1,{\"c\":2,\"d\":\"x\"}]}", "b = [1, { c = 2, d = \"x\" }]\n");
    try expectTomlText("{\"b\":[{\"c\":2},1]}", "b = [{ c = 2 }, 1]\n");
    try expectTomlText("{\"b\":[[{\"c\":{\"d e\":[{}]}}]]}", "b = [[{ c = { \"d e\" = [{}] } }]]\n");
    try expectTomlText("{\"b\":[{\"c\":[[],[{}]]}]}", "[[b]]\nc = [[], [{}]]\n");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"b\":[null]}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"b\":null}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"a\":{\"b\":null}}");
    try expectTranscodeError(zerde.toml, error.TomlNullUnsupported, "{\"a\":[1,{\"b\":null}]}");
}

test "a TOML header has a path of at most 128 bytes, and a table with a longer one is inline" {
    const k63 = comptime longName(63, 'k');
    const k64 = comptime longName(64, 'k');
    const k65 = comptime longName(65, 'k');
    const k128 = comptime longName(128, 'k');
    const k129 = comptime longName(129, 'k');
    try expectTomlText("{\"" ++ k128 ++ "\":{\"x\":1}}", "[" ++ k128 ++ "]\nx = 1\n");
    try expectTomlText("{\"" ++ k129 ++ "\":{\"x\":1}}", k129 ++ " = { x = 1 }\n");
    try expectTomlText("{\"" ++ k129 ++ "\":[{\"x\":{\"y\":1}},{}]}", k129 ++ " = [{ x = { y = 1 } }, {}]\n");
    // The dot between two keys counts, and so do the quotes and the escapes of a key.
    try expectTomlText("{\"" ++ k63 ++ "\":{\"" ++ k64 ++ "\":{}}}", "[" ++ k63 ++ "]\n\n[" ++ k63 ++ "." ++ k64 ++ "]\n");
    try expectTomlText("{\"" ++ k63 ++ "\":{\"" ++ k65 ++ "\":{}}}", "[" ++ k63 ++ "]\n" ++ k65 ++ " = {}\n");
    try expectTomlText("{\"" ++ k65[0..62] ++ " " ++ k63 ++ "\":{}}", "[\"" ++ k65[0..62] ++ " " ++ k63 ++ "\"]\n");
    try expectTomlText("{\"" ++ k63 ++ " " ++ k63 ++ "\":{}}", "\"" ++ k63 ++ " " ++ k63 ++ "\" = {}\n");
    // A header after an inline sibling has the path of its own table again.
    try expectTomlText("{\"a\":{\"" ++ k129 ++ "\":{},\"b\":{}},\"c\":{}}", "[a]\n" ++ k129 ++ " = {}\n\n[a.b]\n\n[c]\n");
}

/// `value` inside `count` lists, or tables, or a table around a list for each, and a table around all when `rooted`.
fn wrapped(arena: std.mem.Allocator, value: zerde.Value, count: usize, lists: bool, tables: bool, rooted: bool) !zerde.Value {
    var outer = value;
    for (0..count) |level| {
        // Each inner value is copied before `outer` changes.
        if (lists) {
            const items = try arena.dupe(zerde.Value, &.{outer});
            outer = .{ .array = items };
        }
        if (tables or (rooted and level + 1 == count)) {
            const entries = try arena.dupe(zerde.value.Entry, &.{.{ .key = .{ .bytes = "a", .allocated = false }, .value = outer }});
            outer = .{ .object = entries };
        }
    }
    return outer;
}

/// `most` levels of `wrapped` are written and read back, and one more is `err`.
fn expectMostLevels(comptime Format: type, err: anyerror, value: zerde.Value, lists: bool, tables: bool, rooted: bool, most: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try support.writeValue(Format, &out.writer, try wrapped(arena, value, most, lists, tables, rooted));
    _ = try zerde.value.parseSlice(Format, arena, out.written());
    try std.testing.expectError(err, support.writeValue(Format, &out.writer, try wrapped(arena, value, most + 1, lists, tables, rooted)));
}

test "a write of a dynamic value counts every container that its read opens" {
    const number: zerde.Value = .{ .integer = 1 };
    const bytes: zerde.Value = .{ .bytes = .{ .bytes = "x", .allocated = false } };
    // The root is one container, a list of tables is two, and bytes are read back as a list.
    try expectMostLevels(zerde.toml, error.TomlNestingTooDeep, number, true, false, true, 127);
    try expectMostLevels(zerde.toml, error.TomlNestingTooDeep, .{ .object = &.{} }, true, true, true, 63);
    try expectMostLevels(zerde.toml, error.TomlNestingTooDeep, number, false, true, true, 128);
    try expectMostLevels(zerde.toml, error.TomlNestingTooDeep, bytes, false, true, true, 127);
    inline for (.{ zerde.json, zerde.yaml, zerde.zon }, .{ error.JsonNestingTooDeep, error.YamlNestingTooDeep, error.ZonNestingTooDeep }) |Format, err| {
        for ([_]bool{ true, false }) |lists| {
            try expectMostLevels(Format, err, number, lists, !lists, false, 128);
            try expectMostLevels(Format, err, bytes, lists, !lists, false, 127);
        }
        try expectMostLevels(Format, err, number, true, true, false, 64);
    }
    // These have a byte string of their own. The root of BSON is an object.
    inline for (.{ zerde.cbor, zerde.msgpack, zerde.bson }, .{ error.CborNestingTooDeep, error.MsgpackNestingTooDeep, error.BsonNestingTooDeep }) |Format, err| {
        try expectMostLevels(Format, err, number, true, true, false, 64);
        try expectMostLevels(Format, err, bytes, false, true, false, 128);
        try expectMostLevels(Format, err, bytes, true, false, true, 127);
    }
}

test "a dynamic value's keys, text and numbers are refused where the format cannot hold them" {
    try expectTranscodeError(zerde.bson, error.InvalidBsonKey, "{\"a\\u0000b\":1}");
    try expectTranscodeError(zerde.zon, error.InvalidZonKey, "{\"a\\u0000b\":1}");
    try expectTranscodeError(zerde.zon, error.InvalidZonKey, "{\"\":1}");
    try expectTranscodeError(zerde.cbor, error.CborIntegerOutOfRange, "-170141183460469231731687303715884105728");
    try expectTranscodeError(zerde.msgpack, error.IntegerOverflow, "18446744073709551616");
    try expectTranscodeError(zerde.bson, error.BsonIntegerOutOfRange, "{\"a\":9223372036854775808}");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_]f64{ std.math.inf(f64), std.math.nan(f64) }) |n| {
        try std.testing.expectError(error.NonFiniteFloat, support.writeValue(zerde.json, &out.writer, .{ .float = n }));
    }
    const text: zerde.Value = .{ .string = .{ .bytes = "\xff", .allocated = false } };
    var in_value = [_]zerde.value.Entry{.{ .key = .{ .bytes = "k", .allocated = false }, .value = text }};
    var in_key = [_]zerde.value.Entry{.{ .key = .{ .bytes = "\xff", .allocated = false }, .value = .null }};
    var in_table = [_]zerde.value.Entry{.{ .key = .{ .bytes = "\xff", .allocated = false }, .value = .{ .object = &.{} } }};
    inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack }) |Format| {
        try std.testing.expectError(error.InvalidUtf8, support.writeValue(Format, &out.writer, .{ .object = &in_value }));
        try std.testing.expectError(error.InvalidUtf8, support.writeValue(Format, &out.writer, .{ .object = &in_table }));
        if (Format != zerde.toml) try std.testing.expectError(error.InvalidUtf8, support.writeValue(Format, &out.writer, .{ .object = &in_key }));
    }
}

test "a MessagePack write takes each integer that MessagePack holds, whatever the sign of its type" {
    inline for (.{ .{ std.math.maxInt(i64), "\xcf\x7f\xff\xff\xff\xff\xff\xff\xff" }, .{ 1 << 63, "\xcf\x80\x00\x00\x00\x00\x00\x00\x00" }, .{ std.math.maxInt(u64), "\xcf\xff\xff\xff\xff\xff\xff\xff\xff" }, .{ std.math.minInt(i64), "\xd3\x80\x00\x00\x00\x00\x00\x00\x00" } }) |case| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serialize(zerde.msgpack, &out.writer, .{ .integer = case[0] });
        try std.testing.expectEqualStrings(case[1], out.written());
        try zerde.serialize(zerde.msgpack, &out.writer, @as(i128, case[0]));
        try std.testing.expectEqualStrings(case[1] ++ case[1], out.written());
        try std.testing.expectEqual(@as(i128, case[0]), try zerde.parseSlice(zerde.msgpack, i128, allocator, case[1]));
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.IntegerOverflow, zerde.serialize(zerde.msgpack, &out.writer, @as(i128, std.math.minInt(i64) - 1)));
}

test "a dynamic value writes every TOML table path that the reader takes" {
    for ([_]usize{ 65, 127 }) |parts| {
        const path = try pieceRepeated("a.", parts - 1);
        defer allocator.free(path);
        const input = try std.mem.concat(allocator, u8, &.{ "[", path, "a]\nb = 1\n" });
        defer allocator.free(input);
        var value = try zerde.value.parseSlice(zerde.toml, allocator, input);
        defer value.deinit(allocator);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serialize(zerde.toml, &out.writer, value);
        var back = try zerde.value.parseSlice(zerde.toml, allocator, out.written());
        defer back.deinit(allocator);
        try std.testing.expect(value.eql(back));
        // One table more is refused by both.
        if (parts == 127) {
            var entry = [_]zerde.value.Entry{.{ .key = .{ .bytes = "a", .allocated = false }, .value = value }};
            try std.testing.expectError(error.TomlNestingTooDeep, zerde.value.serialize(zerde.toml, &out.writer, .{ .object = &entry }));
            const deeper = try std.mem.concat(allocator, u8, &.{ "[a.", path, "a]\nb = 1\n" });
            defer allocator.free(deeper);
            try std.testing.expectError(error.TomlNestingTooDeep, zerde.value.parseSlice(zerde.toml, allocator, deeper));
        }
    }
}

test "a type with a hook for one direction has its options checked and used in the other" {
    const Child = struct { text: []const u8 };
    const Encoded = struct {
        child: Child,
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            try encoder.writeText(self.child.text);
        }
    };
    const bound = .{ .fields = .{ .text = .{ .max_len = 4 } } };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.parseSliceWith(zerde.json, Encoded, allocator, "{\"child\":{\"text\":\"longer\"}}", bound, .{}));
    const Decoded = struct {
        child: Child,
        pub fn zerdeDecode(_: std.mem.Allocator, _: anytype) anyerror!@This() {
            return .{ .child = .{ .text = "" } };
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, Decoded{ .child = .{ .text = "x" } }, .{ .fields = .{ .text = .{ .rename = "t" } } }, .{});
    try std.testing.expectEqualStrings("{\"child\":{\"t\":\"x\"}}", out.written());
}

test "a dynamic value keeps a float a float" {
    inline for (.{ zerde.json, zerde.zon }) |Format| {
        for ([_]f64{ 2.0, -0.0, 1e39, 5e-324 }) |n| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try support.writeValue(Format, &out.writer, .{ .float = n });
            const back = try zerde.value.parseSlice(Format, allocator, out.written());
            try std.testing.expectEqual(@as(u64, @bitCast(n)), @as(u64, @bitCast(back.float)));
        }
    }
}

/// Builds random dynamic values in an arena.
const RandomValue = struct {
    random: std.Random,
    arena: std.mem.Allocator,

    const texts = [_][]const u8{ "", "a", "b c", "\"", "\\", "\n", "\t", "\x00", "\x1f", "\x7f", "\u{85}", "\u{2028}", "\u{feff}x", "é", "😀", "null", "true", "yes", "1", "1e3", "-", "- a", "a: b", "a #b", "#", "'", "[", "{", "...", "---", " x", "x ", ".inf", "~", "=", "." };
    const integers = [_]i128{ 0, 1, -1, 127, 128, -128, -129, 255, 256, 65535, 65536, -32768, -32769, 1 << 31, (1 << 31) - 1, -(1 << 31) - 1, 1 << 63, (1 << 63) - 1, -(1 << 63), 1 << 64, std.math.maxInt(i128), std.math.minInt(i128) };
    const floats = [_]f64{ 0.0, -0.0, 1.0, 0.1, -2.5, 1e21, 1e-7, 1e300, 5e-324, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64) };

    fn text(self: RandomValue) !zerde.value.Bytes {
        var bytes: std.ArrayList(u8) = .empty;
        for (0..self.random.uintLessThan(usize, 3)) |_| try bytes.appendSlice(self.arena, texts[self.random.uintLessThan(usize, texts.len)]);
        return .{ .bytes = bytes.items, .allocated = false };
    }

    fn any(self: RandomValue, depth: usize) anyerror!zerde.Value {
        return switch (self.random.uintLessThan(u8, if (depth == 0) 6 else 10)) {
            0 => .null,
            1 => .{ .bool = self.random.boolean() },
            2 => .{ .integer = integers[self.random.uintLessThan(usize, integers.len)] },
            3 => .{ .float = floats[self.random.uintLessThan(usize, floats.len)] },
            4, 5 => .{ .string = try self.text() },
            6, 7 => blk: {
                const items = try self.arena.alloc(zerde.Value, self.random.uintLessThan(usize, 4));
                for (items) |*item| item.* = try self.any(depth - 1);
                break :blk .{ .array = items };
            },
            else => try self.object(depth),
        };
    }

    /// An object whose keys differ, since every read refuses a repeated key.
    fn object(self: RandomValue, depth: usize) anyerror!zerde.Value {
        var entries: std.ArrayList(zerde.value.Entry) = .empty;
        adding: for (0..self.random.uintLessThan(usize, 5)) |_| {
            const key = try self.text();
            for (entries.items) |entry| if (std.mem.eql(u8, entry.key.bytes, key.bytes)) continue :adding;
            try entries.append(self.arena, .{ .key = key, .value = try self.any(depth -| 1) });
        }
        return .{ .object = entries.items };
    }
};

/// `value` without what a round trip through `Format` can change: the order of the members in TOML, which are sorted here, and the kind
/// of an empty container in ZON, which has one form for both.
fn withoutForm(comptime Format: type, arena: std.mem.Allocator, value: zerde.Value) anyerror!zerde.Value {
    switch (value) {
        .array => |items| {
            if (Format == zerde.zon and items.len == 0) return .{ .object = &.{} };
            const copy = try arena.alloc(zerde.Value, items.len);
            for (copy, items) |*item, from| item.* = try withoutForm(Format, arena, from);
            return .{ .array = copy };
        },
        .object => |entries| {
            const copy = try arena.alloc(zerde.value.Entry, entries.len);
            for (copy, entries) |*entry, from| entry.* = .{ .key = from.key, .value = try withoutForm(Format, arena, from.value) };
            if (Format == zerde.toml) std.sort.insertion(zerde.value.Entry, copy, {}, struct {
                fn less(_: void, a: zerde.value.Entry, b: zerde.value.Entry) bool {
                    return std.mem.lessThan(u8, a.key.bytes, b.key.bytes);
                }
            }.less);
            return .{ .object = copy };
        },
        else => return value,
    }
}

test "a random dynamic value is refused by a write or reads back equal, in every format" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(1);
    const builder: RandomValue = .{ .random = prng.random(), .arena = arena };
    var written: [7]usize = @splat(0);
    for (0..3_000) |_| {
        defer _ = arena_state.reset(.retain_capacity);
        const value = try builder.object(3);
        inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack }, 0..) |Format, index| {
            var out: std.Io.Writer.Allocating = .init(arena);
            if (support.writeValue(Format, &out.writer, value)) |_| {
                written[index] += 1;
                const back = try zerde.value.parseSlice(Format, arena, out.written());
                if (!(try withoutForm(Format, arena, value)).eql(try withoutForm(Format, arena, back))) {
                    std.debug.print("{s}:\n{s}\n", .{ @typeName(Format), out.written() });
                    return error.TestUnexpectedResult;
                }
            } else |_| {}
        }
    }
    // The check means something only where a write succeeds.
    for (written) |count| try std.testing.expect(count > 300);
}

test "a deterministic CBOR write of a Value is that of the typed write" {
    const Doc = struct { bb: []const u32, a: f64, at: zerde.Timestamp };
    const doc: Doc = .{ .bb = &.{ 1, 2 }, .a = 1.5, .at = .{ .nanoseconds = 0 } };
    var typed: std.Io.Writer.Allocating = .init(allocator);
    defer typed.deinit();
    try zerde.serializeWith(zerde.cbor, &typed.writer, doc, .{}, .{ .deterministic = true });

    var entries = [_]zerde.Value{ .{ .integer = 1 }, .{ .integer = 2 } };
    var object = [_]zerde.value.Entry{
        .{ .key = .{ .bytes = "bb", .allocated = false }, .value = .{ .array = &entries } },
        .{ .key = .{ .bytes = "at", .allocated = false }, .value = .{ .timestamp = doc.at } },
        .{ .key = .{ .bytes = "a", .allocated = false }, .value = .{ .float = 1.5 } },
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serializeWith(allocator, zerde.cbor, &out.writer, .{ .object = &object }, .{ .deterministic = true });
    try std.testing.expectEqualSlices(u8, typed.written(), out.written());
    try zerde.cbor.verifyStrict(out.written(), true);

    object[1].key.bytes = "bb";
    try std.testing.expectError(error.DuplicateField, zerde.value.serializeWith(allocator, zerde.cbor, &out.writer, .{ .object = &object }, .{ .deterministic = true }));
}

test "a deterministic CBOR write of a Value refuses a tagged item, after the check of any write" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const write = zerde.value.serializeWith;
    const tagged: zerde.Value = .{ .native = .{ .bytes = "\xd8\x64\x00", .allocated = false, .kind = .cbor } };
    try std.testing.expectError(error.UnexpectedTag, write(allocator, zerde.cbor, &out.writer, tagged, .{ .deterministic = true }));
    const untagged: zerde.Value = .{ .native = .{ .bytes = "\x00", .allocated = false, .kind = .cbor } };
    try std.testing.expectError(error.InvalidNative, write(allocator, zerde.cbor, &out.writer, untagged, .{ .deterministic = true }));
    const foreign: zerde.Value = .{ .native = .{ .bytes = "07:32:00", .allocated = false, .kind = .toml } };
    try std.testing.expectError(error.NativeValue, write(allocator, zerde.cbor, &out.writer, foreign, .{ .deterministic = true }));
    try write(allocator, zerde.cbor, &out.writer, tagged, .{ .deterministic = false });
}

test "a YAML write of a Value indents by the width the call states" {
    var parsed = try zerde.value.parseSlice(zerde.json, allocator, "{\"a\":{\"b\":[1,{\"c\":2}]}}");
    defer parsed.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serializeWith(allocator, zerde.yaml, &out.writer, parsed, .{ .indent_width = 4 });
    try std.testing.expectEqualStrings("\"a\":\n    \"b\":\n        - 1\n        -\n            \"c\": 2", out.written());
    var back = try zerde.value.parseSlice(zerde.yaml, allocator, out.written());
    defer back.deinit(allocator);
    try std.testing.expect(back.eql(parsed));
}
