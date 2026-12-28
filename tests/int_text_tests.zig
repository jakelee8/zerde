//! The serde option `int_text`: an integer that JSON carries as the text of its digits.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
/// A read that is given this allocator, and succeeds or fails for another reason than memory, allocates nothing.
const no_memory = std.testing.failing_allocator;
const expectJsonText = support.expectJsonText;

inline fn zeros(comptime count: usize) *const [count]u8 {
    return &@as([count]u8, @splat('0'));
}

fn expectRead(comptime T: type, expected: T, text: []const u8, comptime serde_cfg: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const got = try zerde.parseSliceWith(zerde.json, T, arena.allocator(), text, serde_cfg, .{});
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRoundTrip(comptime T: type, value: T, text: []const u8, comptime serde_cfg: anytype) !void {
    try expectJsonText(text, value, serde_cfg, .{});
    try expectRead(T, value, text, serde_cfg);
}

fn Carried(comptime T: type) type {
    return struct {
        v: T,
        pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
    };
}

const Flags = packed struct(u8) { low: u4, _: u4 = 0 };

const Level = enum(u8) {
    low,
    high = 200,
    pub const serde = .{ .enum_repr = .integer };
};

test "an integer is written as a string of its digits and read from one, at the edges of its type" {
    try expectRoundTrip(Carried(u64), .{ .v = 0 }, "{\"v\":\"0\"}", .{});
    try expectRoundTrip(Carried(i64), .{ .v = -1 }, "{\"v\":\"-1\"}", .{});
    try expectRoundTrip(Carried(u64), .{ .v = std.math.maxInt(u64) }, "{\"v\":\"18446744073709551615\"}", .{});
    try expectRoundTrip(Carried(i64), .{ .v = std.math.minInt(i64) }, "{\"v\":\"-9223372036854775808\"}", .{});
    try expectRoundTrip(Carried(u128), .{ .v = std.math.maxInt(u128) }, "{\"v\":\"340282366920938463463374607431768211455\"}", .{});
    try expectRoundTrip(Carried(u256), .{ .v = std.math.maxInt(u256) }, std.fmt.comptimePrint("{{\"v\":\"{d}\"}}", .{std.math.maxInt(u256)}), .{});
    try expectRoundTrip(Carried(Flags), .{ .v = .{ .low = 9 } }, "{\"v\":\"9\"}", .{});
    try expectRoundTrip(Carried(Level), .{ .v = .high }, "{\"v\":\"200\"}", .{});
    const Open = enum(u128) { _ };
    try expectRoundTrip(Carried(Open), .{ .v = @fromBackingInt(std.math.maxInt(u128)) }, "{\"v\":\"340282366920938463463374607431768211455\"}", .{ .enum_repr = .integer });
    // A number is read too.
    try expectRead(Carried(u64), .{ .v = std.math.maxInt(u64) }, "{\"v\":18446744073709551615}", .{});
    try expectRead(Carried(Flags), .{ .v = .{ .low = 9 } }, "{\"v\":9}", .{});
    try expectRead(Carried(Level), .{ .v = .high }, "{\"v\":200}", .{});
}

test "the text is a JSON number, and reads as the number does" {
    try expectRead(Carried(u8), .{ .v = 2 }, "{\"v\":\"2.0\"}", .{});
    try expectRead(Carried(u8), .{ .v = 100 }, "{\"v\":\"1e2\"}", .{});
    try expectRead(Carried(u128), .{ .v = 1_000_000_000_000_000_000_000 }, "{\"v\":\"1e+21\"}", .{});
    try expectRead(Carried(u8), .{ .v = 0 }, "{\"v\":\"-0\"}", .{});
    try expectRead(Carried(u8), .{ .v = 1 }, "{\"v\":\"\\u0031\"}", .{});
    try expectRead(Carried(Level), .{ .v = .high }, "{\"v\":\"2e2\"}", .{});
}

fn expectRefused(comptime T: type, expected: anyerror, comptime text: []const u8) !void {
    try std.testing.expectError(expected, zerde.json.parseSlice(Carried(T), no_memory, "{\"v\":\"" ++ text ++ "\"}"));
}

test "a text that is no number, or one that the field does not take, is refused without an allocation" {
    for ([_][]const u8{ "+1", "01", "-01", "1_0", " 1", "1 ", "", "-", "null", "1.", "1e", "0x1", "Infinity" }) |text| {
        var buffer: [32]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "{{\"v\":\"{s}\"}}", .{text});
        try std.testing.expectError(error.InvalidNumber, zerde.json.parseSlice(Carried(u64), no_memory, input));
    }
    try expectRefused(u64, error.InvalidNumber, zeros(1000));
    try expectRefused(u64, error.InvalidNumber, "\\u0030" ++ zeros(1000));
    try expectRefused(u8, error.UnexpectedType, "1.5");
    try expectRefused(u8, error.IntegerOverflow, "256");
    try expectRefused(u8, error.IntegerOverflow, "-1");
    try expectRefused(Level, error.InvalidEnumTag, "256");
    try expectRefused(Level, error.InvalidEnumTag, "1");
    try expectRefused(Flags, error.InvalidValue, "16");
}

test "a text is at most 64 bytes longer than the digits of its type" {
    // Three digits for a `u8`, so 67 bytes: `1.` and 65 zeros.
    const longest = "1." ++ zeros(65);
    try expectRead(Carried(u8), .{ .v = 1 }, "{\"v\":\"" ++ longest ++ "\"}", .{});
    try expectRead(Carried(u8), .{ .v = 1 }, "{\"v\":\"\\u0031" ++ longest[1..] ++ "\"}", .{});
    try expectRefused(u8, error.InvalidNumber, longest ++ "0");
    try expectRefused(u8, error.InvalidNumber, "\\u0031" ++ longest[1..] ++ "0");
    // Twenty for an `i64`, whose sign is one of the 64.
    try expectRefused(i64, error.InvalidNumber, "-1." ++ zeros(81));
    try expectRead(Carried(i64), .{ .v = -1 }, "{\"v\":\"-1." ++ zeros(80) ++ "\"}", .{});
    // An enum's bound is that of its tag type: three digits for `Level`.
    try expectRefused(Level, error.InvalidNumber, "200." ++ zeros(64));
    try expectRead(Carried(Level), .{ .v = .high }, "{\"v\":\"200." ++ zeros(63) ++ "\"}", .{});
}

test "max_string_len counts the text" {
    const cfg = .{ .limits = .{ .max_string_len = 3 } };
    const ok = try zerde.parseSliceWith(zerde.json, Carried(u64), no_memory, "{\"v\":\"123\"}", .{}, cfg);
    try std.testing.expectEqual(@as(u64, 123), ok.v);
    try std.testing.expectError(error.StringTooLong, zerde.parseSliceWith(zerde.json, Carried(u64), no_memory, "{\"v\":\"1234\"}", .{}, cfg));
}

test "max_items counts the text as it counts the number" {
    // The object, its key and the value.
    for ([_][]const u8{ "{\"v\":7}", "{\"v\":\"7\"}" }) |input| {
        const enough = try zerde.parseSliceWith(zerde.json, Carried(u64), no_memory, input, .{}, .{ .limits = .{ .max_items = 3 } });
        try std.testing.expectEqual(@as(u64, 7), enough.v);
        try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(zerde.json, Carried(u64), no_memory, input, .{}, .{ .limits = .{ .max_items = 2 } }));
    }
}

test "another token gives the error that it gives without the option" {
    const Plain = struct { v: u64 };
    inline for (.{ u64, Level, Flags }) |T| {
        const Without = struct { v: T };
        for ([_][]const u8{ "{\"v\":true}", "{\"v\":[", "{\"v\":null}", "{\"v\":{}}", "{\"v\":01}", "{\"v\":" }) |input| {
            const expected = if (zerde.json.parseSlice(Without, no_memory, input)) |_| return error.TestExpectedError else |err| err;
            try std.testing.expectError(expected, zerde.json.parseSlice(Carried(T), no_memory, input));
        }
    }
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.json.parseSlice(Plain, no_memory, "{\"v\":"));
}

test "an optional, a pointer and a nested optional carry the option to their integer" {
    const Held = struct {
        a: ?u64,
        b: *const u64,
        c: ??u64 = null,
        d: ?u64 = null,
        pub const serde = .{ .fields = .{
            .a = .{ .int_text = true },
            .b = .{ .int_text = true },
            .c = .{ .int_text = true },
            .d = .{ .int_text = true, .optional = .absent },
        } };
    };
    const five: u64 = 5;
    try expectRoundTrip(Held, .{ .a = null, .b = &five, .c = @as(?u64, null), .d = 2 }, "{\"a\":null,\"b\":\"5\",\"c\":null,\"d\":\"2\"}", .{});
    try expectRoundTrip(Held, .{ .a = 3, .b = &five, .c = @as(?u64, 4), .d = null }, "{\"a\":\"3\",\"b\":\"5\",\"c\":\"4\"}", .{});
    try std.testing.expectError(error.UnexpectedType, zerde.json.parseSlice(Held, no_memory, "{\"d\":null}"));
}

test "bounds apply to the value of the text" {
    const Bounded = struct {
        v: u64,
        pub const serde = .{ .fields = .{ .v = .{ .int_text = true, .min = 2, .max = 9 } } };
    };
    try expectRead(Bounded, .{ .v = 9 }, "{\"v\":\"9\"}", .{});
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Bounded, no_memory, "{\"v\":\"10\"}"));
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSlice(Bounded, no_memory, "{\"v\":\"1\"}"));
}

const Nested = struct {
    list: []const u64,
    array: [2]i64,
    lists: []const []const u64,
    map: zerde.SortedMap(u64),
};

const nested_options = .{
    .list = .{ .elem = .{ .int_text = true } },
    .array = .{ .elem = .{ .int_text = true } },
    .lists = .{ .elem = .{ .elem = .{ .int_text = true } } },
    .map = .{ .elem = .{ .int_text = true } },
};

const nested_value: Nested = .{
    .list = &.{ 1, 2 },
    .array = .{ -3, 4 },
    .lists = &.{ &.{5}, &.{} },
    .map = .{ .entries = &.{.{ .key = "a", .value = 6 }} },
};

const nested_text = "{\"list\":[\"1\",\"2\"],\"array\":[\"-3\",\"4\"],\"lists\":[[\"5\"],[]],\"map\":{\"a\":\"6\"}}";

test "the items of a list and an array and the values of a sorted map take the option in elem, at any depth" {
    try expectRoundTrip(Nested, nested_value, nested_text, .{ .fields = nested_options });
    const Stated = struct {
        list: []const u64,
        array: [2]i64,
        lists: []const []const u64,
        map: zerde.SortedMap(u64),
        pub const serde = .{ .fields = nested_options };
    };
    try expectRoundTrip(Stated, .{ .list = nested_value.list, .array = nested_value.array, .lists = nested_value.lists, .map = nested_value.map }, nested_text, .{});
}

test "the call's word for a field comes before the type's" {
    const off = .{ .fields = .{ .v = .{ .int_text = false } } };
    try expectRoundTrip(Carried(u64), .{ .v = 7 }, "{\"v\":7}", off);
    try std.testing.expectError(error.InvalidNumber, zerde.parseSliceWith(zerde.json, Carried(u64), no_memory, "{\"v\":\"7\"}", off, .{}));
    const Plain = struct { v: u64 };
    try expectRoundTrip(Plain, .{ .v = 7 }, "{\"v\":\"7\"}", .{ .fields = .{ .v = .{ .int_text = true } } });
}

test "an enum that only the call puts in integer form is text" {
    const Name = enum { a, b };
    const Plain = struct { v: Name };
    try expectRoundTrip(Plain, .{ .v = .b }, "{\"v\":\"1\"}", .{ .enum_repr = .integer, .fields = .{ .v = .{ .int_text = true } } });
}

test "a list, a struct by position and a tagged union carry the option of their members" {
    const Pair = struct {
        a: u64,
        b: u64,
        pub const serde = .{ .struct_repr = .array, .fields = .{ .b = .{ .int_text = true } } };
    };
    const Event = union(enum) {
        at: u64,
        count: u64,
        pub const serde = .{ .fields = .{ .at = .{ .int_text = true } } };
    };
    const Doc = struct { pair: Pair, events: []const Event };
    try expectRoundTrip(Doc, .{ .pair = .{ .a = 1, .b = 2 }, .events = &.{ .{ .at = 3 }, .{ .count = 4 } } }, "{\"pair\":[1,\"2\"],\"events\":[{\"at\":\"3\"},{\"count\":4}]}", .{});
}

const Id = union(enum) {
    id: u64,
    flag: bool,
    list: []const u64,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .id = .{ .int_text = true }, .list = .{ .elem = .{ .int_text = true } } } };
};

test "an untagged variant with the option takes a number and a string" {
    try expectRoundTrip(Id, .{ .id = 9007199254740993 }, "\"9007199254740993\"", .{});
    try expectRead(Id, .{ .id = 3 }, "3", .{});
    try expectRoundTrip(Id, .{ .list = &.{ 1, 2 } }, "[\"1\",\"2\"]", .{});
    const kinds = zerde.reflect.variantKinds(zerde.json, Id, .{});
    try std.testing.expect(kinds[0].eql(.initMany(&.{ .integer, .string })));
    try std.testing.expect(kinds[2].eql(.initOne(.array)));
    // CBOR has no such text.
    try std.testing.expect(zerde.reflect.variantKinds(zerde.cbor, Id, .{})[0].eql(.initOne(.integer)));

    // With a float variant, a number that the integer type does not hold goes to it, and a string does not.
    const Number = union(enum) {
        small: u8,
        other: f64,
        pub const serde = .{ .union_repr = .untagged, .fields = .{ .small = .{ .int_text = true } } };
    };
    try expectRead(Number, .{ .other = 300 }, "300", .{});
    try expectRead(Number, .{ .small = 3 }, "\"3\"", .{});
    try std.testing.expectError(error.IntegerOverflow, zerde.json.parseSlice(Number, no_memory, "\"300\""));
}

fn diagnose(comptime T: type, err: anyerror, input: []const u8) !zerde.Diagnostic {
    var diagnostic: zerde.Diagnostic = .{};
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    try std.testing.expectError(err, zerde.parseSliceWithDiagnostics(zerde.json, T, arena.allocator(), input, &diagnostic, .{}, .{}));
    return diagnostic;
}

fn expectKinds(diagnostic: zerde.Diagnostic, offset: usize, expected: anytype, found: @FieldType(@FieldType(@FieldType(zerde.Diagnostic, "detail"), "type_mismatch"), "found")) !void {
    try std.testing.expect(diagnostic.detail == .type_mismatch);
    try std.testing.expect(diagnostic.detail.type_mismatch.expected.eql(.initMany(expected)));
    try std.testing.expectEqual(found, diagnostic.detail.type_mismatch.found);
    try std.testing.expectEqual(@as(?usize, offset), diagnostic.location.offset);
}

test "a diagnostic of a refused text names both kinds and the start of the value" {
    try expectKinds(try diagnose(Carried(u64), error.InvalidNumber, "{\"v\": \"+1\"}"), 6, &.{ .integer, .string }, .string);
    try expectKinds(try diagnose(Carried(u64), error.UnexpectedType, "{\"v\": \"1.5\"}"), 6, &.{ .integer, .string }, .string);
    try expectKinds(try diagnose(Carried(?*const Flags), error.InvalidNumber, "{\"v\": \"+1\"}"), 6, &.{ .integer, .string, .null }, .string);
    try expectKinds(try diagnose(Carried(u64), error.InvalidNumber, "{\"v\": true}"), 6, &.{ .integer, .string }, .bool);
    try expectKinds(try diagnose(Carried(Level), error.InvalidNumber, "{\"v\": \"+1\"}"), 6, &.{ .integer, .string }, .string);
    // A number that is refused is reported as without the option.
    const plain = try diagnose(struct { v: *const u8 }, error.IntegerOverflow, "{\"v\": 256}");
    const number = try diagnose(Carried(*const u8), error.IntegerOverflow, "{\"v\": 256}");
    try std.testing.expectEqual(plain.location.offset, number.location.offset);
    // In a list, and in an untagged union, which names its own kinds.
    const list = try diagnose(struct {
        v: []const u64,
        pub const serde = .{ .fields = .{ .v = .{ .elem = .{ .int_text = true } } } };
    }, error.InvalidNumber, "{\"v\": [\"1\", \"+1\"]}");
    try expectKinds(list, 12, &.{ .integer, .string }, .string);
    try expectKinds(try diagnose(Id, error.InvalidNumber, "\"+1\""), 0, &.{ .integer, .string, .bool, .array }, .string);
    const Outer = union(enum) {
        inner: union(enum) {
            id: u64,
            pub const serde = .{ .union_repr = .untagged, .fields = .{ .id = .{ .int_text = true } } };
        },
        none: void,
        pub const serde = .{ .union_repr = .untagged };
    };
    try expectKinds(try diagnose(Outer, error.InvalidNumber, " \"+1\""), 1, &.{ .integer, .string, .null }, .string);
    const Held = struct { v: ?*const Id };
    try expectKinds(try diagnose(Held, error.InvalidNumber, "{\"v\": \"+1\"}"), 6, &.{ .integer, .string, .bool, .array, .null }, .string);
}

test "a diagnostic of a text that a number would be refused for says where the text starts" {
    const overflow = try diagnose(Carried(*const u8), error.IntegerOverflow, "{\"v\": \"256\"}");
    try std.testing.expectEqual(@as(?usize, 6), overflow.location.offset);
    const tag = try diagnose(Carried(Level), error.InvalidEnumTag, "{\"v\": \"1\"}");
    try std.testing.expectEqual(@as(?usize, 6), tag.location.offset);
    const bits = try diagnose(Carried(Flags), error.InvalidValue, "{\"v\": \"16\"}");
    try std.testing.expectEqual(@as(?usize, 6), bits.location.offset);
    const variant = try diagnose(Id, error.IntegerOverflow, "\"-1\"");
    try std.testing.expectEqual(@as(?usize, 0), variant.location.offset);
    try std.testing.expect(variant.detail == .value_out_of_range);
}

test "the other formats hold the integer, in the bytes they have without the option" {
    const Without = struct { a: u64, b: Flags, c: Level, d: []const u64 };
    const With = struct {
        a: u64,
        b: Flags,
        c: Level,
        d: []const u64,
        pub const serde = .{ .fields = .{ .a = .{ .int_text = true }, .b = .{ .int_text = true }, .c = .{ .int_text = true }, .d = .{ .elem = .{ .int_text = true } } } };
    };
    const without: Without = .{ .a = 1 << 40, .b = .{ .low = 3 }, .c = .high, .d = &.{7} };
    const with: With = .{ .a = without.a, .b = without.b, .c = without.c, .d = without.d };
    inline for (.{ zerde.cbor, zerde.msgpack, zerde.bson, zerde.yaml, zerde.toml, zerde.zon, zerde.bin }) |Format| {
        var expected: std.Io.Writer.Allocating = .init(allocator);
        defer expected.deinit();
        try zerde.serialize(Format, &expected.writer, without);
        var got: std.Io.Writer.Allocating = .init(allocator);
        defer got.deinit();
        try zerde.serialize(Format, &got.writer, with);
        try std.testing.expectEqualSlices(u8, expected.written(), got.written());
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expectEqualDeep(with, try zerde.parseSlice(Format, With, arena.allocator(), got.written()));
    }
}

test "a canonical write carries the integers that a JSON number would not hold" {
    const value: u64 = (1 << 53) + 1;
    try expectJsonText("{\"v\":\"9007199254740993\"}", Carried(u64){ .v = value }, .{}, .{ .canonical = true });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InexactNumber, zerde.serializeWith(zerde.json, &out.writer, struct { v: u64 }{ .v = value }, .{}, .{ .canonical = true }));
    out.clearRetainingCapacity();
    try zerde.json.serializeCanonical(allocator, &out.writer, Carried(u64){ .v = value }, .{}, .{});
    try std.testing.expectEqualStrings("{\"v\":\"9007199254740993\"}", out.written());
}

test "a resumable write of a wide integer fits every window, as text and as a number" {
    const Wide = struct {
        plain: u256,
        text: u256,
        list: []const i256,
        pub const serde = .{ .fields = .{ .text = .{ .int_text = true }, .list = .{ .elem = .{ .int_text = true } } } };
    };
    const value: Wide = .{ .plain = std.math.maxInt(u256), .text = std.math.maxInt(u256), .list = &.{ std.math.minInt(i256), std.math.minInt(i256) } };
    try support.expectWindows(zerde.json, Wide, value, .{}, .{});
    // The text is longer than every other token, so it sets the smallest window.
    const Widest = struct {
        v: u512,
        pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
    };
    try support.expectWindows(zerde.json, Widest, .{ .v = std.math.maxInt(u512) }, .{}, .{});
}

test "a wire read takes integers as text into buffers of exactly the stated size" {
    const Row = struct {
        id: u64,
        ids: []const i64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .id = .{ .int_text = true }, .ids = .{ .max_len = 2, .elem = .{ .int_text = true } } } };
    };
    const cfg = .{ .limits = .{ .max_input_bytes = 256 } };
    const bound = comptime zerde.wire.sizes(.{ .whole = zerde.json }, Row, .{}, cfg);
    _ = try support.decodeWithin(zerde.json, Row, bound, "{\"id\":\"\\u0031\",\"ids\":[\"-9223372036854775808\",\"2\"]}", cfg);
}

// Go 1.26.8 encoding/json: json.Marshal of a struct with `ID int64`, `Amount uint64`, `Parent *int64` and `Small int32`, each
// tagged `,string`: two values.
const go_extremes = "{\"id\":\"-9223372036854775808\",\"amount\":\"18446744073709551615\",\"parent\":\"9007199254740993\",\"small\":\"0\"}";
const go_nil = "{\"id\":\"1\",\"amount\":\"2\",\"parent\":null,\"small\":\"-3\"}";

// google.golang.org/protobuf v1.36.10 protojson.Marshal of descriptorpb.UninterpretedOption with PositiveIntValue
// math.MaxUint64 and NegativeIntValue math.MinInt64, and of wrapperspb.Int64(9007199254740993).
const protojson_option = "{\"positiveIntValue\":\"18446744073709551615\",\"negativeIntValue\":\"-9223372036854775808\"}";
const protojson_int64 = "\"9007199254740993\"";

test "the integers that Go and protojson send as strings are read" {
    const Order = struct {
        id: i64,
        amount: u64,
        parent: ?i64,
        small: i32,
        pub const serde = .{ .fields = .{ .id = .{ .int_text = true }, .amount = .{ .int_text = true }, .parent = .{ .int_text = true }, .small = .{ .int_text = true } } };
    };
    try expectRoundTrip(Order, .{ .id = std.math.minInt(i64), .amount = std.math.maxInt(u64), .parent = 9007199254740993, .small = 0 }, go_extremes, .{});
    try expectRoundTrip(Order, .{ .id = 1, .amount = 2, .parent = null, .small = -3 }, go_nil, .{});
    const Option = struct {
        positiveIntValue: u64,
        negativeIntValue: i64,
        pub const serde = .{ .fields = .{ .positiveIntValue = .{ .int_text = true }, .negativeIntValue = .{ .int_text = true } } };
    };
    try expectRead(Option, .{ .positiveIntValue = std.math.maxInt(u64), .negativeIntValue = std.math.minInt(i64) }, protojson_option, .{});
    const Int64 = union(enum) {
        value: i64,
        pub const serde = .{ .union_repr = .untagged, .fields = .{ .value = .{ .int_text = true } } };
    };
    try expectRead(Int64, .{ .value = 9007199254740993 }, protojson_int64, .{});
}

test "reflection says which fields and variants carry their integers as text" {
    const Doc = struct {
        a: u64,
        b: []const u64,
        c: u64,
        pub const serde = .{ .fields = .{ .a = .{ .int_text = true }, .b = .{ .elem = .{ .int_text = true } } } };
    };
    const fields = comptime zerde.reflect.fields(Doc, .{});
    try std.testing.expect(fields[0].int_text and fields[1].int_text and !fields[2].int_text);
    try std.testing.expect(comptime zerde.reflect.fields(Doc, .{ .fields = .{ .c = .{ .int_text = true } } })[2].int_text);
    const variants = comptime zerde.reflect.variants(Id, .{});
    try std.testing.expect(variants[0].int_text and !variants[1].int_text and variants[2].int_text);
}
