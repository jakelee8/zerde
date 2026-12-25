//! What other encoders write. Each fixture is the output of a real encoder; the comment above it names the encoder, its version
//! and the call.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSlice(Format, T, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.parseSlice(Format, T, allocator, input));
}

// ---- MessagePack members whose key is no text -------------------------------------------------------------------------

// msgpack-python 1.2.4 (CPython 3.14.10): packb({1: 5, b"k": 3, 1.5: 4, None: 6, (7,): 8, "a": 9})
const python_mixed_keys = "\x86\x01\x05\xc4\x01k\x03\xcb\x3f\xf8\x00\x00\x00\x00\x00\x00\x04\xc0\x06\x91\x07\x08\xa1a\x09";

test "a struct skips a MessagePack member whose key is no text" {
    try expectRead(zerde.msgpack, struct { a: u8 }, .{ .a = 9 }, python_mixed_keys);
    const Strict = struct {
        a: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try expectRefused(zerde.msgpack, Strict, error.UnknownField, python_mixed_keys);
}

test "a MessagePack key that is no text is checked for a repeat, and for what it holds" {
    const A = struct { a: u8 = 0 };
    // Hand-written: {1: 0, 1: 0}, and the integer 1 spelled two ways.
    try expectRefused(zerde.msgpack, A, error.DuplicateField, "\x82\x01\x00\x01\x00");
    try expectRefused(zerde.msgpack, A, error.DuplicateField, "\x82\x01\x00\xcc\x01\x00");
    // Hand-written: a key that is a map which repeats a key, and a key that nests too deeply.
    try expectRefused(zerde.msgpack, A, error.DuplicateField, "\x81\x82\x01\x00\x01\x00\x00");
    try expectRefused(zerde.msgpack, A, error.MsgpackNestingTooDeep, "\x81" ++ @as([128]u8, @splat(0x91)) ++ "\x00\x00");
    // The key and its value are both taken: the member after it is the next one.
    try expectRead(zerde.msgpack, A, .{ .a = 3 }, "\x82\x92\x01\x02\x92\x03\x04\xa1a\x03");
}

// ---- the JSON byte order mark -----------------------------------------------------------------------------------------

// CPython 3.14.10 json: json.dumps({"name": "Ada", "n": 1}).encode("utf-8-sig")
const python_bom = "\xef\xbb\xbf{\"name\": \"Ada\", \"n\": 1}";

test "a JSON read skips one byte order mark before the text" {
    const Person = struct { name: []const u8, n: u8 };
    try expectRead(zerde.json, Person, .{ .name = "Ada", .n = 1 }, python_bom);
    var value = try zerde.value.parseSlice(zerde.json, allocator, python_bom);
    defer value.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), value.object.len);

    // Only one, and only before the text.
    try expectRefused(zerde.json, Person, error.UnexpectedToken, "\xef\xbb\xbf" ++ python_bom);
    try expectRefused(zerde.json, []const u8, error.UnexpectedToken, " \xef\xbb\xbf\"a\"");
}

test "canonicalize takes a byte order mark, and verifyCanonical refuses it" {
    const canonical = try zerde.json.canonicalize(allocator, python_bom);
    defer allocator.free(canonical);
    try std.testing.expectEqualStrings("{\"n\":1,\"name\":\"Ada\"}", canonical);
    try zerde.json.verifyCanonical(canonical);
    try std.testing.expectError(error.NonCanonicalJson, zerde.json.verifyCanonical("\xef\xbb\xbf{}"));
}

test "a diagnostic's offset counts the byte order mark" {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.UnexpectedToken, zerde.parseSliceWithDiagnostics(zerde.json, struct { n: []const u8 }, allocator, python_bom[0..3] ++ "{\"n\":1}", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?usize, 8), diagnostic.location.offset);
}

// ---- null for a list or a map -----------------------------------------------------------------------------------------

/// What a nil slice and map are: empty, unless the field is optional.
const Nils = struct {
    list: []const u32 = &.{ 1, 2 },
    map: zerde.SortedMap(u32),
    bytes: ?[]const u32 = null,
};
const nils: Nils = .{ .list = &.{}, .map = .{ .entries = &.{} } };

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var bytes: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}

test "a null for a list or a map is read as empty, and an optional keeps it apart" {
    // Go 1.26.8 encoding/json: json.Marshal(Doc{}) of nil fields
    try expectRead(zerde.json, Nils, nils, "{\"list\":null,\"map\":null,\"bytes\":null}");
    // github.com/fxamacker/cbor/v2 2.5.0: cbor.Marshal(Doc{}) of nil fields; cbor2 6.3.0 writes the same for None
    try expectRead(zerde.cbor, Nils, nils, &hex("a3646c697374f6636d6170f6656279746573f6"));
    // msgpack-python 1.2.4: packb({"list": None, "map": None, "bytes": None})
    try expectRead(zerde.msgpack, Nils, nils, &hex("83a46c697374c0a36d6170c0a56279746573c0"));
    // pymongo 4.20.3: bson.encode({"list": None, "map": None, "bytes": None})
    try expectRead(zerde.bson, Nils, nils, &hex("170000000a6c697374000a6d6170000a62797465730000"));
    // PyYAML 6.0.5: yaml.safe_dump({"list": None, "map": None, "bytes": None}), which sorts the keys
    try expectRead(zerde.yaml, Nils, nils, "bytes: null\nlist: null\nmap: null\n");
    // Zig 0.17.1: std.zon.stringify.serialize(.{ .list = null, .map = null, .bytes = null }, ...)
    try expectRead(zerde.zon, Nils, nils, ".{.list=null,.map=null,.bytes=null}");
}

test "a null at the root, in a list and as the value of a sorted map is read as empty" {
    const Lists = []const []const u8;
    try expectRead(zerde.json, []const Lists, &.{ &.{}, &.{"a"} }, "[null,[\"a\"]]");
    try expectRead(zerde.cbor, zerde.SortedMap([]const u8), .{ .entries = &.{} }, "\xf6");
    try expectRead(zerde.json, zerde.SortedMap([]const u32), .{ .entries = &.{.{ .key = "a", .value = &.{} }} }, "{\"a\":null}");
    try expectRead(zerde.yaml, []const u32, &.{}, "");
    try expectRead(zerde.yaml, zerde.SortedMap(u32), .{ .entries = &.{} }, "");
}

test "a null for a list or a map obeys the bounds, and is refused where the type has no empty value" {
    const Bounded = struct {
        list: []const u8 = "",
        items: []const u32 = &.{},
        map: zerde.SortedMap(u32) = .{ .entries = &.{} },
        pub const serde = .{ .fields = .{ .items = .{ .min_len = 1 }, .map = .{ .min_len = 1 } } };
    };
    try expectRefused(zerde.json, Bounded, error.LengthOutOfBounds, "{\"items\":null}");
    try expectRefused(zerde.json, Bounded, error.LengthOutOfBounds, "{\"map\":null}");
    // Text, a fixed array and a struct have no empty value of a null.
    try expectRefused(zerde.json, Bounded, error.UnexpectedToken, "{\"list\":null}");
    try expectRefused(zerde.cbor, [2]u32, error.UnexpectedType, "\xf6");
    try expectRefused(zerde.msgpack, [2]u32, error.UnexpectedType, "\xc0");
    try expectRefused(zerde.yaml, struct { a: [2]u32 }, error.UnexpectedType, "a: null\n");
    try expectRefused(zerde.zon, struct { a: struct {} }, error.UnexpectedType, ".{ .a = null }");
    try expectRefused(zerde.json, struct {}, error.UnexpectedToken, "null");
    try expectRefused(zerde.json, []const u32, error.UnexpectedToken, "nil");
    try expectRefused(zerde.cbor, []const u32, error.UnexpectedType, "\xf7");
    try expectRefused(zerde.cbor, zerde.SortedMap(u32), error.UnexpectedType, "\xf7");
    try expectRefused(zerde.msgpack, []const u32, error.UnexpectedType, "\xc2");
    try expectRefused(zerde.msgpack, zerde.SortedMap(u32), error.UnexpectedType, "\xc2");
    // pymongo 4.20.3: bson.encode({"a": 1})
    try expectRefused(zerde.bson, struct { a: []const u32 }, error.UnexpectedType, &hex("0c0000001061000100000000"));
    try expectRefused(zerde.bson, struct { a: zerde.SortedMap(u32) }, error.UnexpectedType, &hex("0c0000001061000100000000"));
    try expectRefused(zerde.json, []const u32, error.UnexpectedToken, "");
}

test "a strict CBOR read refuses a null for a list and for a map" {
    const strict = .{ .mode = zerde.cbor.Mode.strict };
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith([]const u32, allocator, "\xf6", .{}, strict));
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(zerde.SortedMap(u32), allocator, "\xf6", .{}, strict));
    const restricted = .{ .allowed_simple_values = &.{.boolean} };
    try std.testing.expectError(error.UnexpectedToken, zerde.cbor.parseSliceWith([]const u32, allocator, "\xf6", .{}, restricted));
}

test "a layout takes a null for a list and for a map as empty" {
    const T = struct { list: []const u32, map: zerde.SortedMap(u32) };
    const input = "{\"list\":null,\"map\":null}";
    var region: [256]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    const wire_value = try zerde.wire.decode(zerde.json, T, &arena, @intFromPtr(&region), region[0..input.len], .{}, .{});
    try std.testing.expectEqual(@as(u32, 0), wire_value.list.len);
    try std.testing.expectEqual(@as(u32, 0), wire_value.map.entries.len);
}
