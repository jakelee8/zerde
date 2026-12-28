//! A struct by position (`serde.struct_repr = .array`): written as an array of its fields in declaration order, and read from
//! such an array or from a map with its names.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

const wire = zerde.wire;
const self_describing = .{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml, zerde.zon };
const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
const det = .{ .deterministic = true };

const Point = struct {
    x: i32,
    y: i32,
    label: ?[]const u8 = null,
    pub const serde = .{ .struct_repr = .array };
};

const Pair = struct {
    a: u8,
    b: []const u8,
    pub const serde = .{ .struct_repr = .array };
};

const Shape = struct { at: Point, ends: []const Pair };

const ShapeByPosition = struct {
    at: Point,
    ends: []const Pair,
    pub const serde = .{ .struct_repr = .array };
};

const at: Point = .{ .x = 1, .y = -2 };
const ends: []const Pair = &.{ .{ .a = 7, .b = "a" }, .{ .a = 8, .b = "b" } };
const shape: Shape = .{ .at = at, .ends = ends };
const by_position: ShapeByPosition = .{ .at = at, .ends = ends };

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var bytes: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}

fn written(comptime Format: type, value: anytype, comptime format_cfg: anytype) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try zerde.serializeWith(Format, &out.writer, value, .{}, format_cfg);
    return out;
}

fn expectWritten(comptime Format: type, value: anytype, comptime format_cfg: anytype, expected: []const u8) !void {
    var out = try written(Format, value, format_cfg);
    defer out.deinit();
    try std.testing.expectEqualStrings(expected, out.written());
}

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSlice(Format, T, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.parseSlice(Format, T, allocator, input));
}

test "a struct by position reads and writes what serde writes for a tuple struct and a struct by position" {
    // rmp-serde 1.3.1: rmp_serde::to_vec of struct Shape { at: Point { x: i32, y: i32, label: Option<String> }, ends:
    // Vec<Pair(u8, String)> }, which writes every struct by position
    const positions = hex("929301fec0929207a1619208a162");
    try expectRead(zerde.msgpack, ShapeByPosition, by_position, &positions);
    try expectWritten(zerde.msgpack, by_position, .{}, &positions);
    // rmp-serde 1.3.1: rmp_serde::to_vec_named of the same, which writes the named structs as maps
    const named = hex("82a2617483a17801a179fea56c6162656cc0a4656e6473929207a1619208a162");
    try expectRead(zerde.msgpack, Shape, shape, &named);
    try expectRead(zerde.msgpack, ShapeByPosition, by_position, &named);
    // ciborium 0.2.2: ciborium::into_writer of the same
    const ciborium = hex("a2626174a3617801617921656c6162656cf664656e6473828207616182086162");
    try expectRead(zerde.cbor, Shape, shape, &ciborium);
    try expectRead(zerde.cbor, ShapeByPosition, by_position, &ciborium);
    // serde_json 1.0.157: serde_json::to_string of the same
    const json = "{\"at\":{\"x\":1,\"y\":-2,\"label\":null},\"ends\":[[7,\"a\"],[8,\"b\"]]}";
    try expectRead(zerde.json, Shape, shape, json);
    try expectRead(zerde.json, ShapeByPosition, by_position, json);
}

test "a struct by position reads and writes what fxamacker/cbor writes with toarray" {
    // github.com/fxamacker/cbor/v2 2.5.0: cbor.Marshal of a map struct of at, a `toarray` struct, and ends, a slice of them
    const fxamacker = hex("a2626174830121f664656e6473828207616182086162");
    try expectRead(zerde.cbor, Shape, shape, &fxamacker);
    try expectWritten(zerde.cbor, shape, det, &fxamacker);
    const got = try zerde.cbor.parseSliceWith(Shape, allocator, &fxamacker, .{ .deny_unknown_fields = true }, .{});
    defer zerde.free(allocator, got);
}

test "a struct by position reads what msgpack-go writes with as_array" {
    // github.com/vmihailenco/msgpack/v5 5.4.1: msgpack.Marshal of a struct of At, an `as_array` struct, and Ends, a slice of
    // them; its int32 fields take four bytes
    const input = hex("82a2617493d200000001d2fffffffec0a4656e64739292cc07a16192cc08a162");
    try expectRead(zerde.msgpack, Shape, shape, &input);
}

test "a struct by position goes through every format" {
    const Labelled = struct {
        at: Point,
        ends: []const Pair,
        fixed: [2]Pair,
        maybe: ?Pair,
    };
    const value: Labelled = .{ .at = .{ .x = 3, .y = 4, .label = "here" }, .ends = ends, .fixed = .{ ends[1], ends[0] }, .maybe = ends[0] };
    inline for (self_describing ++ .{zerde.bin}) |Format| {
        var out = try written(Format, value, .{});
        defer out.deinit();
        try expectRead(Format, Labelled, value, out.written());
    }
}

test "the written form of a struct by position in the text formats" {
    const Doc = struct { p: Pair, list: []const Pair };
    const value: Doc = .{ .p = ends[0], .list = ends };
    try expectWritten(zerde.json, value, .{}, "{\"p\":[7,\"a\"],\"list\":[[7,\"a\"],[8,\"b\"]]}");
    try expectWritten(zerde.toml, value, .{}, "p = [7, \"a\"]\nlist = [[7, \"a\"], [8, \"b\"]]\n");
    // The binary format writes every struct by position and ignores the option.
    const Plain = struct { a: u8, b: []const u8 };
    var plain = try written(zerde.bin, Plain{ .a = 7, .b = "a" }, .{});
    defer plain.deinit();
    try expectWritten(zerde.bin, ends[0], .{}, plain.written());
}

test "a struct by position without fields is an empty array" {
    const Empty = struct {
        pub const serde = .{ .struct_repr = .array };
    };
    const Doc = struct { e: Empty };
    try expectWritten(zerde.json, Doc{ .e = .{} }, .{}, "{\"e\":[]}");
    try expectWritten(zerde.yaml, Doc{ .e = .{} }, .{}, "e: []");
    inline for (self_describing) |Format| {
        var out = try written(Format, Doc{ .e = .{} }, .{});
        defer out.deinit();
        try expectRead(Format, Doc, .{ .e = .{} }, out.written());
    }
    try expectRefused(zerde.json, Doc, error.LengthMismatch, "{\"e\":[1]}");
}

test "an array of a struct by position holds exactly its fields" {
    // A stated length (CBOR, MessagePack) and one that the end of the array tells (JSON, CBOR of indefinite length, YAML).
    try expectRefused(zerde.cbor, Pair, error.LengthMismatch, &hex("8107"));
    try expectRefused(zerde.cbor, Pair, error.LengthMismatch, &hex("8307616101"));
    try expectRefused(zerde.cbor, Pair, error.LengthMismatch, &hex("9f07ff"));
    try expectRefused(zerde.cbor, Pair, error.LengthMismatch, &hex("9f0761610101ff"));
    try expectRead(zerde.cbor, Pair, .{ .a = 7, .b = "a" }, &hex("9f076161ff"));
    try expectRefused(zerde.msgpack, Pair, error.LengthMismatch, &hex("9107"));
    try expectRefused(zerde.msgpack, Pair, error.LengthMismatch, &hex("9307a16101"));
    try expectRefused(zerde.json, Pair, error.LengthMismatch, "[7]");
    try expectRefused(zerde.json, Pair, error.LengthMismatch, "[7,\"a\",1]");
    try expectRefused(zerde.yaml, Pair, error.LengthMismatch, "[7, a, 1]");
    try expectRefused(zerde.zon, Pair, error.LengthMismatch, ".{7}");
    // Null is not an empty list here, and a scalar is no struct.
    try expectRefused(zerde.json, Pair, error.UnexpectedToken, "null");
    try expectRefused(zerde.json, Pair, error.UnexpectedToken, "7");
    try expectRefused(zerde.msgpack, Pair, error.UnexpectedType, &hex("c0"));
    // A struct that states no position has no order to read.
    try expectRefused(zerde.json, struct { a: u8 }, error.UnexpectedToken, "[7]");
}

test "a failed read of a struct by position frees what it read" {
    try expectRefused(zerde.json, Point, error.UnexpectedToken, "[1,2,3]");
    try expectRefused(zerde.json, Pair, error.LengthMismatch, "[1,\"text\",\"more\"]");
    try expectRefused(zerde.json, ShapeByPosition, error.UnexpectedToken, "[[1,2,\"a\"],[[1,\"b\"],7]]");
    try expectRefused(zerde.json, struct {
        b: []const u8,
        a: u8,
        pub const serde = .{ .struct_repr = .array };
    }, error.InvalidNumber, "[\"text\",null]");
    const Checked = struct {
        name: []const u8,
        pub const serde = .{ .struct_repr = .array };
        pub fn check(self: @This()) !void {
            if (self.name.len == 0 or self.name[0] != 'a') return error.BadName;
        }
    };
    try expectRead(zerde.json, Checked, .{ .name = "ab" }, "[\"ab\"]");
    try expectRefused(zerde.json, Checked, error.BadName, "[\"b\"]");
    try expectRefused(zerde.json, Checked, error.LengthMismatch, "[\"ab\",1]");
}

test "a struct by position reads a map with its names, with their defaults and the rules of a map" {
    const Named = struct {
        first_name: []const u8,
        age: u8 = 9,
        pub const serde = .{ .struct_repr = .array, .rename_all = .kebab_case };
    };
    try expectRead(zerde.json, Named, .{ .first_name = "a" }, "{\"first-name\":\"a\"}");
    try expectRead(zerde.json, Named, .{ .first_name = "a", .age = 1 }, "{\"age\":1,\"other\":2,\"first-name\":\"a\"}");
    try expectRefused(zerde.json, Named, error.MissingField, "{\"age\":1}");
    try expectRefused(zerde.json, Named, error.DuplicateField, "{\"age\":1,\"first-name\":\"a\",\"age\":1}");
    // The array is every field: no default fills one.
    try expectRefused(zerde.json, Named, error.LengthMismatch, "[\"a\"]");
    const Strict = struct {
        a: u8,
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
    };
    try expectRefused(zerde.json, Strict, error.UnknownField, "{\"a\":1,\"b\":2}");
    // ZON's `.{}` is an empty struct as much as an empty list, and only the former is a value of this type.
    const Defaults = struct {
        a: u8 = 1,
        pub const serde = .{ .struct_repr = .array };
    };
    try expectRead(zerde.zon, Defaults, .{}, ".{}");
    // A field that must be present says so of the map; the array has every field.
    const Nullable = struct {
        a: ?u8,
        pub const serde = .{ .struct_repr = .array, .fields = .{ .a = .{ .optional = .nullable } } };
    };
    try expectRefused(zerde.json, Nullable, error.MissingField, "{}");
    try expectRead(zerde.json, Nullable, .{ .a = null }, "[null]");
}

test "the options of a call that need keys do not apply to a struct by position" {
    const T = struct {
        second: ?u8 = null,
        first: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    const value: T = .{ .first = 1 };
    const call = .{
        .omit_null_fields = true,
        .field_order = .bytewise,
        .declared_in_order = true,
        .fields = .{ .second = .{ .key = 4, .optional = .absent } },
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, call, det);
    try std.testing.expectEqualSlices(u8, &hex("82f601"), out.written());
    // A generator is told the same order, though the names sort the other way.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, comptime zerde.reflect.writeOrder(T, zerde.cbor, call, det));
    const got = try zerde.cbor.parseSliceWith(T, allocator, out.written(), call, .{});
    try std.testing.expectEqualDeep(value, got);
    // In a map the field has its name, and takes a null.
    var map: std.Io.Writer.Allocating = .init(allocator);
    defer map.deinit();
    const Map = struct { first: u8, second: ?u8 };
    try zerde.serialize(zerde.json, &map.writer, Map{ .first = 1, .second = null });
    try std.testing.expectEqualDeep(value, try zerde.json.parseSliceWith(T, allocator, map.written(), call, .{}));
    // A call that renames a field renames it in the map.
    const renamed = .{ .fields = .{ .first = .{ .rename = "one" } } };
    try std.testing.expectEqualDeep(value, try zerde.json.parseSliceWith(T, allocator, "{\"one\":1}", renamed, .{}));
}

test "canonical JSON writes a struct by position as its array" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.json.serializeCanonical(allocator, &out.writer, Pair{ .a = 7, .b = "a" }, .{}, .{});
    try std.testing.expectEqualStrings("[7,\"a\"]", out.written());
}

test "the choice of bytes of a field reaches it in the array of a struct by position" {
    const T = struct {
        digest: [2]u8,
        blob: zerde.ByteString,
        pub const serde = .{ .struct_repr = .array, .bytes = .base64, .fields = .{ .blob = .{ .bytes = .list } } };
    };
    const value: T = .{ .digest = .{ 1, 2 }, .blob = .{ .bytes = "\x03" } };
    try expectWritten(zerde.json, value, .{}, "[\"AQI=\",[3]]");
    try expectRead(zerde.json, T, value, "[\"AQI=\",[3]]");
}

test "a strict CBOR read takes the array of a struct by position alone" {
    const bytes = hex("83f601f5");
    const T = struct {
        a: ?u8,
        b: u8,
        c: bool,
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
    };
    const got = try zerde.cbor.parseSliceWith(T, allocator, &bytes, .{}, strict);
    try std.testing.expectEqualDeep(T{ .a = null, .b = 1, .c = true }, got);
    const map = hex("a36161f6616201616361f5");
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(T, allocator, &map, .{}, strict));
    // What is neither is a type error, not another spelling.
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(T, allocator, &hex("07"), .{}, strict));
}

const Outer = struct {
    pair: Pair,
    list: []const Pair,
    pub const serde = .{ .struct_repr = .array };
};

fn readInChunks(comptime T: type, arena: std.mem.Allocator, input: []const u8, cut: usize) !T {
    var decoder = zerde.resumable.Decoder(T, .{}, chunk_read).init(.{}, arena);
    _ = try decoder.feed(input[0..cut]);
    _ = try decoder.feed(input[cut..]);
    return decoder.finish();
}

const chunk_read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 64 } };

test "a resumable read and write of a struct by position stop at every token" {
    // Longer than one window, so the write stops at many tokens of the arrays.
    const many: [16]Pair = @splat(ends[1]);
    const value: Outer = .{ .pair = ends[0], .list = &many };
    var out = try written(zerde.cbor, value, det);
    defer out.deinit();
    const input = out.written();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for (0..input.len + 1) |cut| {
        _ = arena.reset(.retain_capacity);
        try std.testing.expectEqualDeep(value, try readInChunks(Outer, arena.allocator(), input, cut));
    }
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        var whole = try written(Format, value, det_of(Format));
        defer whole.deinit();
        var writer = zerde.resumable.Writer(Format, Outer, .{}, det_of(Format)).init();
        var window: [128]u8 = undefined;
        var parts: std.Io.Writer.Allocating = .init(allocator);
        defer parts.deinit();
        while (true) {
            const filled = try writer.fill(value, window[0..@TypeOf(writer).min_window]);
            try parts.writer.writeAll(window[0..filled.len]);
            if (filled.done) break;
        }
        try std.testing.expectEqualStrings(whole.written(), parts.written());
    }
}

fn det_of(comptime Format: type) if (Format == zerde.cbor) @TypeOf(det) else @TypeOf(.{}) {
    return if (Format == zerde.cbor) det else .{};
}

test "the smallest window of a resumable write holds no name of a struct by position" {
    const Short = struct {
        a: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    const Long = struct {
        a_name_of_many_more_bytes_than_one: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    try std.testing.expectEqual(
        zerde.resumable.Writer(zerde.json, Short, .{}, .{}).min_window,
        zerde.resumable.Writer(zerde.json, Long, .{}, .{}).min_window,
    );
}

test "a resumable read refuses the map of a struct by position, and a wrong count" {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const map = hex("a26161076162616" ++ "1");
    try std.testing.expectError(error.NonDeterministicEncoding, readInChunks(Pair, arena.allocator(), &map, 1));
    try std.testing.expectError(error.LengthMismatch, readInChunks(Pair, arena.allocator(), &hex("8107"), 1));
    try std.testing.expectError(error.UnexpectedType, readInChunks(Pair, arena.allocator(), &hex("07"), 0));
    const Checked = struct {
        a: u8,
        pub const serde = .{ .struct_repr = .array };
        pub fn check(self: @This()) !void {
            if (self.a != 1) return error.NotOne;
        }
    };
    try std.testing.expectEqual(Checked{ .a = 1 }, try readInChunks(Checked, arena.allocator(), &hex("8101"), 1));
    try std.testing.expectError(error.NotOne, readInChunks(Checked, arena.allocator(), &hex("8102"), 1));
}

const Tagged = union(enum) {
    pair: Pair,
    point: struct { x: u8 },
    pub const serde = .{ .union_repr = .untagged };
};

test "a struct by position in an untagged union takes an array" {
    const kinds = zerde.reflect.variantKinds(zerde.json, Tagged, .{});
    try std.testing.expect(kinds[0].contains(.array));
    try std.testing.expectEqual(1, kinds[0].count());
    try std.testing.expectEqual(zerde.reflect.structRepr(Pair), .array);
    try std.testing.expectEqual(zerde.reflect.structRepr(Shape), .map);
    inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.toml, zerde.yaml }) |Format| {
        const Doc = struct { v: []const Tagged };
        const value: Doc = .{ .v = &.{ .{ .pair = ends[0] }, .{ .point = .{ .x = 1 } } } };
        var out = try written(Format, value, .{});
        defer out.deinit();
        try expectRead(Format, Doc, value, out.written());
    }
    // A map is the other variant's, though the struct alone takes one.
    try expectRefused(zerde.json, Tagged, error.MissingField, "{\"a\":7,\"b\":\"a\"}");
}

test "a struct by position is inline in TOML" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.TomlNullUnsupported, zerde.serialize(zerde.toml, &out.writer, struct { p: Point }{ .p = at }));
    // A root table or document names its members, so it is read as a map.
    try expectRead(zerde.toml, Pair, ends[0], "a = 7\nb = \"a\"\n");
    // A union with such a payload at the root is a table of one member.
    const Choice = union(enum) { pair: Pair, none };
    try expectWritten(zerde.toml, Choice{ .pair = ends[0] }, .{}, "pair = [7, \"a\"]\n");
    // No name and no member of a struct by position is refused when it is written, so a list of them that is empty is written
    // even where a member takes only null.
    const Nothing = union(enum) {
        none,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Row = struct {
        x: Nothing,
        pub const serde = .{ .struct_repr = .array };
    };
    try expectWritten(zerde.toml, @as(struct { rows: []const Row }, .{ .rows = &.{} }), .{}, "rows = []\n");
}

test "the diagnostic of a struct by position names the field, and the kinds it takes" {
    var diagnostic: zerde.Diagnostic = .{};
    const Doc = struct { p: Pair };
    try std.testing.expectError(error.UnexpectedToken, zerde.parseSliceWithDiagnostics(zerde.json, Doc, allocator, "{\"p\":[7,8]}", &diagnostic, .{}, .{}));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try diagnostic.format(&out.writer, error.UnexpectedToken);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "p.b") != null);
    diagnostic = .{};
    try std.testing.expectError(error.UnexpectedToken, zerde.parseSliceWithDiagnostics(zerde.json, Doc, allocator, "{\"p\":true}", &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.detail.type_mismatch.expected.contains(.array));
    try std.testing.expect(diagnostic.detail.type_mismatch.expected.contains(.object));
}

test "a wire read of a struct by position keeps its layout, and a strict one needs no deny_unknown_fields" {
    const T = struct {
        a: u8,
        b: []const u8 = "def",
        pub const serde = .{ .struct_repr = .array };
    };
    const limits: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 8 } };
    const sizes = comptime wire.sizes(.resumable, T, .{}, limits);
    var output: [sizes.output]u8 align(8) = undefined;
    const input = hex("8207626869");
    var decoder: wire.StreamResumable(T, .{}, limits) = undefined;
    var stream_output: [wire.sizes(.stream, T, .{}, limits).output]u8 align(8) = undefined;
    decoder = .init(&stream_output, 0);
    _ = try decoder.feed(&input);
    const streamed = try decoder.finish();
    try std.testing.expectEqual(@as(u8, 7), streamed.value.a);
    var resumed: wire.Resumable(T, .{}, limits) = .init(&output, @intFromPtr(&output));
    _ = try resumed.feed(&input);
    const whole = try resumed.finish();
    const memory: wire.Memory = .{ .base = @intFromPtr(&output), .regions = &.{&output} };
    try std.testing.expectEqualStrings("hi", try memory.bytesOf(whole.value.b));
}

/// A time, an optional time and a string literal: values that a struct holds whole.
const Stamped = struct {
    at: zerde.Timestamp,
    until: ?zerde.Timestamp,
    kind: *const [4:0]u8,
    pub const serde = .{ .struct_repr = .array };
};

const stamped: Stamped = .{ .at = .{ .nanoseconds = 1_500_000_000 }, .until = null, .kind = "note" };

test "a time and a string literal in a struct by position, through every format" {
    const Doc = struct { s: Stamped, list: []const Stamped };
    const value: Doc = .{ .s = stamped, .list = &.{ stamped, .{ .at = .{ .nanoseconds = 0 }, .until = stamped.at, .kind = "file" } } };
    // TOML has no null in an array.
    inline for (.{ zerde.json, zerde.cbor, zerde.msgpack, zerde.bson, zerde.yaml, zerde.zon, zerde.bin }) |Format| {
        var out = try written(Format, value, .{});
        defer out.deinit();
        try expectRead(Format, Doc, value, out.written());
    }
    try expectWritten(zerde.json, value.s, .{}, "[\"1970-01-01T00:00:01.5Z\",null,\"note\"]");
    const Dated = struct {
        at: zerde.Timestamp,
        local: zerde.toml.Local,
        pub const serde = .{ .struct_repr = .array };
    };
    const dated: struct { d: Dated } = .{ .d = .{ .at = stamped.at, .local = .{ .text = "1979-05-27" } } };
    try expectWritten(zerde.toml, dated, .{}, "d = [1970-01-01T00:00:01.5Z, 1979-05-27]\n");
    try expectRead(zerde.toml, @TypeOf(dated), dated, "d = [1970-01-01T00:00:01.5Z, 1979-05-27]\n");
}

test "a native item in a struct by position" {
    const Ids = struct {
        id: zerde.bson.ObjectId,
        n: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    const ids: struct { i: Ids } = .{ .i = .{ .id = .{ .bytes = "0123456789ab".* }, .n = 1 } };
    var out = try written(zerde.bson, ids, .{});
    defer out.deinit();
    try expectRead(zerde.bson, @TypeOf(ids), ids, out.written());
    const Exts = struct {
        ext: zerde.msgpack.Ext,
        n: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    const exts: Exts = .{ .ext = .{ .type = 3, .data = "data" }, .n = 1 };
    var packed_ext = try written(zerde.msgpack, exts, .{});
    defer packed_ext.deinit();
    try expectRead(zerde.msgpack, Exts, exts, packed_ext.written());
    // The extension is read before the field that fails, and freed.
    const bad = try allocator.dupe(u8, packed_ext.written());
    defer allocator.free(bad);
    bad[bad.len - 1] = 0xc0;
    try expectRefused(zerde.msgpack, Exts, error.UnexpectedType, bad);
}

test "a resumable read and the wire layout of a time and a literal in a struct by position" {
    const Doc = struct {
        list: []const Stamped,
        pub const serde = .{ .struct_repr = .array };
    };
    const value: Doc = .{ .list = &.{ stamped, .{ .at = .{ .nanoseconds = 0 }, .until = stamped.at, .kind = "file" } } };
    var out = try written(zerde.cbor, value, det);
    defer out.deinit();
    const input = out.written();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for (0..input.len + 1) |cut| {
        _ = arena.reset(.retain_capacity);
        try std.testing.expectEqualDeep(value, try readInChunks(Doc, arena.allocator(), input, cut));
    }

    const limits: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 16 } };
    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, Doc, .{}, limits);
    var output: [sizes.output]u8 align(8) = undefined;
    var scratch: [sizes.scratch]u8 = undefined;
    // A span is an offset of 32 bits, so the input lies on the stack beside the output.
    var kept: [128]u8 = undefined;
    const frame = kept[0..input.len];
    @memcpy(frame, input);
    const base = @min(@intFromPtr(&output), @intFromPtr(frame.ptr));
    const decoded = try wire.decode(zerde.cbor, Doc, &output, &scratch, base, frame, .{}, limits);
    const memory: wire.Memory = .{ .base = base, .regions = &.{ &output, frame } };
    var back_arena: std.heap.ArenaAllocator = .init(allocator);
    defer back_arena.deinit();
    try std.testing.expectEqualDeep(value, try wire.fromWire(Doc, null, back_arena.allocator(), memory, decoded.value));
}

test "a strict wire read of a struct by position charges no default, and a lenient one does" {
    const With = struct {
        a: u8,
        b: []const u8 = &@as([5000]u8, @splat('x')),
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
    };
    const Without = struct {
        a: u8,
        b: []const u8,
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
    };
    const HoldsWith = struct {
        list: []const With,
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
        pub fn check(_: @This()) !void {}
    };
    const HoldsWithout = struct {
        list: []const Without,
        pub const serde = .{ .struct_repr = .array, .deny_unknown_fields = true };
        pub fn check(_: @This()) !void {}
    };
    const limits: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 64 } };
    inline for (.{ .{ With, Without }, .{ HoldsWith, HoldsWithout } }) |pair| {
        try std.testing.expectEqual(
            comptime wire.sizes(.{ .whole = zerde.cbor }, pair[1], .{}, limits),
            comptime wire.sizes(.{ .whole = zerde.cbor }, pair[0], .{}, limits),
        );
        try std.testing.expectEqual(
            comptime wire.sizes(.resumable, pair[1], .{}, limits),
            comptime wire.sizes(.resumable, pair[0], .{}, limits),
        );
    }
    // A lenient read takes the map, which may leave the default to be copied.
    const lenient = .{ .limits = .{ .max_string_len = 64, .max_items = 64, .max_input_bytes = 4096 } };
    const with = comptime wire.sizes(.{ .whole = zerde.cbor }, With, .{}, lenient);
    const without = comptime wire.sizes(.{ .whole = zerde.cbor }, Without, .{}, lenient);
    try std.testing.expect(with.output >= without.output + 5000);
}

test "a variant of an untagged union that holds a time is an array like any other" {
    const Choice = union(enum) {
        stamped: Stamped,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    try expectRead(zerde.json, Choice, .{ .stamped = stamped }, "[\"1970-01-01T00:00:01.5Z\",null,\"note\"]");
    try expectRead(zerde.json, Choice, .{ .number = 1 }, "1");
}
