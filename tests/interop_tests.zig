//! What other encoders write. Each fixture is the output of a real encoder; the comment above it names the encoder, its version
//! and the call.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;
const support = @import("support.zig");

/// JSON has no default for bytes, so the reads of this file state one; a list of integers reads under every choice.
const call = .{ .bytes = .base64 };

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSliceWith(Format, T, allocator, input, call, .{});
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    try std.testing.expectError(expected, zerde.parseSliceWith(Format, T, allocator, input, call, .{}));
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
    bytes: zerde.ByteString,
    kept: ?[]const u32 = null,
};
const nils: Nils = .{ .list = &.{}, .map = .{ .entries = &.{} }, .bytes = .{ .bytes = "" } };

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
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith([]const u32, allocator, "\xf6", .{}, strict));
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(zerde.SortedMap(u32), allocator, "\xf6", .{}, strict));
    const restricted = .{ .allowed_simple_values = &.{.boolean} };
    try std.testing.expectError(error.UnexpectedToken, zerde.cbor.parseSliceWith([]const u32, allocator, "\xf6", .{}, restricted));
}

/// Every value a null can stand for as empty, at each place the option of this struct reaches. `Inner` states its own.
const Deny = struct {
    list: []const u32 = &.{},
    map: zerde.SortedMap(u32) = .{ .entries = &.{} },
    bytes: zerde.ByteString = .{ .bytes = "" },
    below: []const ?[1][]const u32 = &.{},
    boxed: ?*const []const u32 = null,
    values: zerde.SortedMap([]const u32) = .{ .entries = &.{} },
    kept: ?[]const u32 = null,
    kept_map: ?zerde.SortedMap(u32) = null,
    kept_bytes: ?zerde.ByteString = null,
    inner: struct { list: []const u32 = &.{9} } = .{},
    pub const serde = .{ .deny_null_lists = true };
};

/// `Deny` without the statement, for the call to make it.
const Allow = struct {
    list: []const u32 = &.{},
    map: zerde.SortedMap(u32) = .{ .entries = &.{} },
    bytes: zerde.ByteString = .{ .bytes = "" },
    below: []const ?[1][]const u32 = &.{},
};

fn expectDenied(comptime Format: type, list: []const u8, map: []const u8, bytes: []const u8) !void {
    for ([_][]const u8{ list, map, bytes }) |input| {
        try expectRefused(Format, Deny, error.UnexpectedType, input);
        try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(Format, Allow, allocator, input, .{ .bytes = .base64, .deny_null_lists = true }, .{}));
        // The call's word comes before the type's.
        const taken = try zerde.parseSliceWith(Format, Deny, allocator, input, .{ .bytes = .base64, .deny_null_lists = false }, .{});
        zerde.free(allocator, taken);
    }
}

test "deny_null_lists refuses a null for a list, a map and a byte string in every format with null" {
    try expectDenied(zerde.json, "{\"list\":null}", "{\"map\":null}", "{\"bytes\":null}");
    try expectDenied(zerde.cbor, "\xa1\x64list\xf6", "\xa1\x63map\xf6", "\xa1\x65bytes\xf6");
    try expectDenied(zerde.msgpack, "\x81\xa4list\xc0", "\x81\xa3map\xc0", "\x81\xa5bytes\xc0");
    try expectDenied(zerde.bson, &hex("0b0000000a6c6973740000"), &hex("0a0000000a6d61700000"), &hex("0c0000000a62797465730000"));
    try expectDenied(zerde.yaml, "list: null\n", "map: null\n", "bytes: null\n");
    try expectDenied(zerde.zon, ".{.list=null}", ".{.map=null}", ".{.bytes=null}");
}

test "deny_null_lists reaches below lists and map values, and into an optional's own value" {
    try expectRefused(zerde.json, Deny, error.UnexpectedType, "{\"below\":[[null]]}");
    try expectRefused(zerde.json, Deny, error.UnexpectedType, "{\"values\":{\"a\":null}}");
    const call_deny = .{ .deny_null_lists = true };
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(zerde.json, []const []const u32, allocator, "[null]", call_deny, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(zerde.json, []const u32, allocator, "null", call_deny, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(zerde.yaml, []const u32, allocator, "", call_deny, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(zerde.json, zerde.SortedMap([]const u32), allocator, "{\"a\":null}", call_deny, .{}));
}

test "deny_null_lists leaves an optional its null, and stops at the next struct" {
    // An optional keeps its null, and a null is a value of the list's optional child.
    try expectRead(zerde.json, Deny, .{ .below = &.{null} }, "{\"kept\":null,\"kept_map\":null,\"kept_bytes\":null,\"boxed\":null,\"below\":[null]}");
    // `inner` states nothing, so it reads a null as empty; the call reaches it.
    try expectRead(zerde.json, Deny, .{ .inner = .{ .list = &.{} } }, "{\"inner\":{\"list\":null}}");
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWith(zerde.json, Deny, allocator, "{\"inner\":{\"list\":null}}", .{ .bytes = .base64, .deny_null_lists = true }, .{}));
}

/// A list of integers at each place that `deny_byte_lists` reaches.
const Bytes = struct {
    fixed: [2]u8 = .{ 0, 0 },
    blob: zerde.ByteString = .{ .bytes = "" },
    maybe: ?[2]u8 = null,
    below: []const ?[1]zerde.ByteString = &.{},
    values: zerde.SortedMap([2]u8) = .{ .entries = &.{} },
    numbers: []const u32 = &.{},
    inner: struct { fixed: [2]u8 = .{ 0, 0 } } = .{},
};

const DenyBytes = struct {
    fixed: [2]u8 = .{ 0, 0 },
    blob: zerde.ByteString = .{ .bytes = "" },
    inner: struct { fixed: [2]u8 = .{ 0, 0 } } = .{},
    pub const serde = .{ .deny_byte_lists = true };
};

fn expectBytes(comptime Format: type, comptime T: type, expected: ?anyerror, input: []const u8, comptime deny: ?bool) !void {
    const cfg = if (deny) |stated| .{ .bytes = .base64, .deny_byte_lists = stated } else .{ .bytes = .base64 };
    if (zerde.parseSliceWith(Format, T, allocator, input, cfg, .{})) |value| {
        zerde.free(allocator, value);
        try std.testing.expect(expected == null);
    } else |err| try std.testing.expectEqual(expected orelse return err, err);
}

fn expectDeniedBytes(comptime Format: type, fixed: []const u8, blob: []const u8) !void {
    for ([_][]const u8{ fixed, blob }) |input| {
        try expectBytes(Format, Bytes, null, input, null);
        try expectBytes(Format, Bytes, error.UnexpectedType, input, true);
        try expectBytes(Format, DenyBytes, error.UnexpectedType, input, null);
        // The call's word comes before the type's.
        try expectBytes(Format, DenyBytes, null, input, false);
    }
}

test "deny_byte_lists refuses a list of integers for bytes in every format that reads one" {
    try expectDeniedBytes(zerde.json, "{\"fixed\":[1,2]}", "{\"blob\":[1,2]}");
    try expectDeniedBytes(zerde.cbor, "\xa1\x65fixed\x82\x01\x02", "\xa1\x64blob\x9f\x01\x02\xff");
    try expectDeniedBytes(zerde.msgpack, "\x81\xa5fixed\x92\x01\x02", "\x81\xa4blob\x92\x01\x02");
    const list = "13000000" ++ "10300001000000" ++ "10310002000000" ++ "00";
    try expectDeniedBytes(zerde.bson, &hex("1f000000" ++ "04666978656400" ++ list ++ "00"), &hex("1e000000" ++ "04626c6f6200" ++ list ++ "00"));
    try expectDeniedBytes(zerde.toml, "fixed = [1, 2]\n", "blob = [1, 2]\n");
    try expectDeniedBytes(zerde.yaml, "fixed: [1, 2]\n", "blob:\n  - 1\n  - 2\n");
    try expectDeniedBytes(zerde.zon, ".{.fixed=.{1,2}}", ".{.blob=.{1,2}}");
}

test "deny_byte_lists of a call holds at every depth, and leaves byte strings and other lists" {
    for ([_][]const u8{
        "{\"maybe\":[1,2]}",
        "{\"below\":[null,[[1,2]]]}",
        "{\"values\":{\"a\":[1,2]}}",
        "{\"inner\":{\"fixed\":[1,2]}}",
    }) |input| {
        try expectBytes(zerde.json, Bytes, null, input, null);
        try expectBytes(zerde.json, Bytes, error.UnexpectedType, input, true);
    }
    try expectBytes(zerde.json, Bytes, null, "{\"fixed\":\"AQI=\",\"blob\":null,\"maybe\":null,\"numbers\":[1,2]}", true);
    try expectBytes(zerde.json, [2]u8, error.UnexpectedType, "[1,2]", true);
    try expectBytes(zerde.cbor, zerde.ByteString, error.UnexpectedType, "\x82\x01\x02", true);
    // A type's word stops at the next struct.
    try expectBytes(zerde.json, DenyBytes, null, "{\"inner\":{\"fixed\":[1,2]}}", null);
    // CBOR has byte strings, so the choice of `.list` for JSON says nothing there.
    const List = struct {
        fixed: [2]u8,
        pub const serde = .{ .bytes = .list };
    };
    try expectBytes(zerde.cbor, List, null, "\xa1\x65fixed\x42\x01\x02", true);
    try expectBytes(zerde.cbor, List, error.UnexpectedType, "\xa1\x65fixed\x82\x01\x02", true);
}

test "a union states deny_byte_lists for its payloads" {
    const Tagged = union(enum) {
        fixed: [2]u8,
        pub const serde = .{ .deny_byte_lists = true };
    };
    const Untagged = union(enum) {
        many: []const [2]u8,
        number: u32,
        pub const serde = .{ .union_repr = .untagged, .deny_byte_lists = true };
    };
    try expectBytes(zerde.json, Tagged, error.UnexpectedType, "{\"fixed\":[1,2]}", null);
    try expectBytes(zerde.json, Untagged, error.UnexpectedType, "[[1,2]]", null);
    try expectBytes(zerde.json, Untagged, null, "[\"AQI=\"]", null);
}

test "wire.decode takes a list of integers for bytes unless deny_byte_lists refuses it" {
    const T = struct {
        fixed: [2]u8,
        blobs: []const zerde.ByteString,
        pub const serde = .{ .bytes = .base64, .deny_unknown_fields = true };
    };
    var region: support.Region = .{};
    inline for (.{
        .{ zerde.json, "{\"fixed\":[1,2],\"blobs\":[]}" },
        .{ zerde.json, "{\"fixed\":\"AQI=\",\"blobs\":[\"AQI=\",[1,2]]}" },
        .{ zerde.cbor, "\xa2\x65fixed\x82\x01\x02\x65blobs\x80" },
        .{ zerde.cbor, "\xa2\x65fixed\x42\x01\x02\x65blobs\x81\x82\x01\x02" },
    }) |case| {
        const input = region.bytes[0..case[1].len];
        @memcpy(input, case[1]);
        const output = region.bytes[1024..2048];
        const scratch = region.bytes[2048..];
        const got = try zerde.wire.decode(case[0], T, output, scratch, region.base(), input, .{}, .{});
        try std.testing.expectEqual([2]u8{ 1, 2 }, got.value.fixed);
        try std.testing.expectError(error.UnexpectedType, zerde.wire.decode(case[0], T, output, scratch, region.base(), input, .{ .deny_byte_lists = true }, .{}));
    }
}

test "a union states deny_null_lists for its payloads" {
    const Tagged = union(enum) {
        list: []const u32,
        map: zerde.SortedMap(u32),
        pub const serde = .{ .deny_null_lists = true };
    };
    const Untagged = union(enum) {
        nested: []const []const u32,
        number: u32,
        pub const serde = .{ .union_repr = .untagged, .deny_null_lists = true };
    };
    try expectRefused(zerde.json, Tagged, error.UnexpectedType, "{\"list\":null}");
    try expectRefused(zerde.json, Tagged, error.UnexpectedType, "{\"map\":null}");
    try expectRefused(zerde.json, Untagged, error.UnexpectedType, "[null]");
    // A struct around the union does not reach its payloads.
    const Plain = union(enum) { list: []const u32 };
    const Around = struct {
        u: Plain,
        pub const serde = .{ .deny_null_lists = true };
    };
    try expectRead(zerde.json, Around, .{ .u = .{ .list = &.{} } }, "{\"u\":{\"list\":null}}");
}

test "a struct by position is refused a null for a list as a struct by name is" {
    const Row = struct {
        list: []const u32,
        pub const serde = .{ .struct_repr = .array, .deny_null_lists = true };
    };
    try expectRefused(zerde.json, Row, error.UnexpectedType, "[null]");
    try expectRefused(zerde.json, Row, error.UnexpectedType, "{\"list\":null}");
}

test "a layout refuses a null for a list under deny_null_lists" {
    const T = struct { list: []const u32 };
    const input = "{\"list\":null}";
    var region: [256]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    try std.testing.expectError(error.UnexpectedType, support.decodeArena(zerde.json, T, &arena, @intFromPtr(&region), region[0..input.len], .{ .deny_null_lists = true }, .{}));
}

test "a layout takes a null for a list and for a map as empty" {
    const T = struct { list: []const u32, map: zerde.SortedMap(u32) };
    const input = "{\"list\":null,\"map\":null}";
    var region: [256]u8 align(16) = undefined;
    @memcpy(region[0..input.len], input);
    var arena = std.heap.FixedBufferAllocator.init(region[input.len..]);
    const wire_value = try support.decodeArena(zerde.json, T, &arena, @intFromPtr(&region), region[0..input.len], .{}, .{});
    try std.testing.expectEqual(@as(u32, 0), wire_value.list.len);
    try std.testing.expectEqual(@as(u32, 0), wire_value.map.entries.len);
}

// ---- base64, both alphabets, with and without padding -----------------------------------------------------------------

test "a base64 text that Go writes is read under either alphabet" {
    const T = struct { b: zerde.ByteString };
    const expected: T = .{ .b = .{ .bytes = "\xfb\xff\xbe\x00" } };
    // Go 1.26.8, the same four bytes: json.Marshal([]byte), and json.Marshal of EncodeToString of base64.RawStdEncoding,
    // base64.URLEncoding and base64.RawURLEncoding
    inline for (.{ "\"+/++AA==\"", "\"+/++AA\"", "\"-_--AA==\"", "\"-_--AA\"" }) |text| {
        inline for (.{ .base64, .base64url }) |choice| {
            const got = try zerde.parseSliceWith(zerde.json, T, allocator, "{\"b\":" ++ text ++ "}", .{ .bytes = choice }, .{});
            defer zerde.free(allocator, got);
            try std.testing.expectEqualDeep(expected, got);
        }
    }
}

// ---- bytes as a list of integers, and CBOR tag 64 ---------------------------------------------------------------------

const Blobs = struct { fixed: [3]u8, blob: zerde.ByteString };
const blobs: Blobs = .{ .fixed = .{ 0, 24, 255 }, .blob = .{ .bytes = "\x01\xc8" } };

test "a byte field reads the list of integers that other encoders write for bytes" {
    // serde_json 1.0.157 (Rust): serde_json::to_string of struct { fixed: [u8; 3], blob: Vec<u8> }
    try expectRead(zerde.json, Blobs, blobs, "{\"fixed\":[0,24,255],\"blob\":[1,200]}");
    // ciborium 0.2.2: ciborium::into_writer of the same struct
    try expectRead(zerde.cbor, Blobs, blobs, &hex("a26566697865648300181818ff64626c6f62820118c8"));
    // rmp-serde 1.3.1: rmp_serde::to_vec_named
    try expectRead(zerde.msgpack, Blobs, blobs, &hex("82a56669786564930018ccffa4626c6f629201ccc8"));
    // bson 3.1.0: bson::serialize_to_vec
    try expectRead(zerde.bson, Blobs, blobs, &hex("3f000000046669786564001a0000001030000000000010310018000000103200ff0000000004626c6f62001300000010300001000000103100c80000000000"));
    // toml 1.2.3 (Rust): toml::to_string
    try expectRead(zerde.toml, Blobs, blobs, "fixed = [0, 24, 255]\nblob = [1, 200]\n");
    // PyYAML 6.0.5: yaml.safe_dump({"fixed": [0, 24, 255], "blob": [1, 200]})
    try expectRead(zerde.yaml, Blobs, blobs, "blob:\n- 1\n- 200\nfixed:\n- 0\n- 24\n- 255\n");
    // Zig 0.17.1: std.zon.stringify.serialize(.{ .fixed = @as([3]u8, ...), .blob = @as([]const u8, &.{ 1, 200 }) }, ...),
    // which writes the array as a tuple and the slice as a string
    try expectRead(zerde.zon, Blobs, blobs, ".{.fixed=.{0,24,255},.blob=\"\\x01\\xc8\"}");
    try expectRead(zerde.zon, Blobs, blobs, ".{.fixed=.{0,24,255},.blob=.{1,200}}");
}

test "a byte field reads CBOR tag 64 as cbor-x writes a Uint8Array" {
    // cbor-x 1.6.11 (npm): encode({ fixed: new Uint8Array([0, 24, 255]), blob: new Uint8Array([1, 200]) })
    const input = hex("b90002656669786564d840430018ff64626c6f62d8404201c8");
    try expectRead(zerde.cbor, Blobs, blobs, &input);
    // The same bytes to an optional field and to the bytes variant of an untagged union.
    const Choice = union(enum) {
        blob: zerde.ByteString,
        list: []const u32,
        pub const serde = .{ .union_repr = .untagged };
    };
    // cbor-x 1.6.11: encode([new Uint8Array([7])])
    try expectRead(zerde.cbor, []const ?zerde.ByteString, &.{.{ .bytes = "\x07" }}, &hex("81d8404107"));
    try expectRead(zerde.cbor, []const ?[1]u8, &.{.{7}}, &hex("81d8404107"));
    try expectRead(zerde.cbor, []const Choice, &.{.{ .blob = .{ .bytes = "\x07" } }}, &hex("81d8404107"));
    // Behind tag 55799, and with a longer spelling of the tag.
    try expectRead(zerde.cbor, zerde.ByteString, .{ .bytes = "\x07" }, &hex("d9d9f7d9d9f7d8404107"));
    try expectRead(zerde.cbor, zerde.ByteString, .{ .bytes = "\x07" }, &hex("d900404107"));
    // Tag 64 around anything but a byte string, any other tag, and a text field are refused.
    try expectRefused(zerde.cbor, zerde.ByteString, error.UnexpectedType, &hex("d8408107"));
    try expectRefused(zerde.cbor, ?zerde.ByteString, error.UnexpectedTag, &hex("d8406107"));
    try expectRefused(zerde.cbor, zerde.ByteString, error.UnexpectedTag, &hex("d8414107"));
    try expectRefused(zerde.cbor, ?zerde.ByteString, error.UnexpectedTag, &hex("d8414107"));
    try expectRefused(zerde.cbor, []const u8, error.UnexpectedTag, &hex("d8404107"));
}

test "a strict CBOR read takes a byte string alone" {
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith([1]u8, allocator, &hex("8107"), .{}, strict));
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &hex("8107"), .{}, strict));
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &hex("f6"), .{}, strict));
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &hex("d8404107"), .{}, strict));
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.parseSliceWith(?zerde.ByteString, allocator, &hex("d8404107"), .{}, strict));
    const restricted = .{ .allowed_tags = &.{1} };
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &hex("d8404107"), .{}, restricted));
}

test "a tag is not a kind to a union that takes no bytes, and a strict read refuses tag 64 as any tag" {
    const Choice = union(enum) {
        int: u32,
        text: []const u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    try expectRefused(zerde.cbor, Choice, error.UnexpectedTag, &hex("d8414107"));
    const strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.parseSliceWith(Choice, allocator, &hex("d8404107"), .{}, strict));
}

test "each item of a byte list is a u8, and the list has the field's length" {
    inline for (.{ [2]u8, zerde.ByteString }) |T| {
        try expectRefused(zerde.json, T, error.IntegerOverflow, "[1,256]");
        try expectRefused(zerde.json, T, error.InvalidNumber, "[1,\"x\"]");
        try expectRefused(zerde.cbor, T, error.IntegerOverflow, &hex("8201190100"));
        try expectRefused(zerde.cbor, T, error.IntegerOverflow, &hex("9f01190100ff"));
        try expectRefused(zerde.msgpack, T, error.UnexpectedType, &hex("9201a178"));
        try expectRefused(zerde.zon, T, error.IntegerOverflow, ".{1,256}");
        try expectRefused(zerde.yaml, T, error.UnexpectedType, "[1, x]");
    }
    try expectRead(zerde.cbor, zerde.ByteString, .{ .bytes = "\x01\x02" }, &hex("9f0102ff"));
    try expectRead(zerde.cbor, [2]u8, .{ 1, 2 }, &hex("9f0102ff"));
    try expectRead(zerde.json, zerde.ByteString, .{ .bytes = "" }, "[]");
    try expectRefused(zerde.json, [2]u8, error.LengthMismatch, "[1]");
    try expectRefused(zerde.json, [2]u8, error.LengthMismatch, "[1,2,3]");
    try expectRefused(zerde.msgpack, [2]u8, error.LengthMismatch, &hex("9101"));
    try expectRefused(zerde.json, [2]u8, error.UnexpectedType, "null");
    try expectRefused(zerde.cbor, [2]u8, error.UnexpectedType, &hex("f6"));
    try expectRefused(zerde.cbor, [2]u8, error.UnexpectedType, &hex("a0"));
    try expectRefused(zerde.cbor, zerde.ByteString, error.UnexpectedType, &hex("a0"));
    try expectRefused(zerde.msgpack, zerde.ByteString, error.UnexpectedType, &hex("80"));
    try expectRefused(zerde.msgpack, zerde.ByteString, error.UnsupportedExtensionType, &hex("d40100"));
    try expectRefused(zerde.msgpack, zerde.ByteString, error.UnexpectedToken, &hex("c1"));
    // pymongo 4.20.3: bson.encode({"a": {}})
    try expectRefused(zerde.bson, struct { a: zerde.ByteString }, error.UnexpectedType, &hex("0d000000036100050000000000"));
    try expectRefused(zerde.bin, [2]u8, error.UnexpectedEndOfInput, "\x01");
    // A list that ends too soon.
    try expectRefused(zerde.json, zerde.ByteString, error.UnexpectedEndOfInput, "[1,");
    try expectRefused(zerde.cbor, zerde.ByteString, error.UnexpectedEndOfInput, &hex("8301"));
}

test "a byte list reads a JSON field whatever its encoding" {
    const T = struct { fixed: [2]u8, blob: zerde.ByteString };
    const value: T = .{ .fixed = .{ 1, 2 }, .blob = .{ .bytes = "\x03" } };
    const got = try zerde.json.parseSliceWith(T, allocator, "{\"fixed\":[1,2],\"blob\":[3]}", .{ .bytes = .base64 }, .{});
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(value, got);
    // An untagged union goes by the kinds of its variants: a list is not its bytes variant.
    const Choice = union(enum) {
        blob: zerde.ByteString,
        int: u32,
        pub const serde = .{ .union_repr = .untagged, .bytes = .base64 };
    };
    try expectRefused(zerde.json, Choice, error.UnexpectedType, "[1]");
}

test "a byte list is held to max_len and max_string_len as a byte string is" {
    const Capped = struct {
        b: zerde.ByteString,
        pub const serde = .{ .bytes = .string, .fields = .{ .b = .{ .min_len = 2, .max_len = 3 } } };
    };
    try expectRefused(zerde.json, Capped, error.LengthOutOfBounds, "{\"b\":[1]}");
    try expectRefused(zerde.json, Capped, error.LengthOutOfBounds, "{\"b\":null}");
    try expectRefused(zerde.json, Capped, error.LengthOutOfBounds, "{\"b\":[1,2,3,4]}");
    try expectRefused(zerde.msgpack, Capped, error.LengthOutOfBounds, &hex("81a1629401020304"));
    try expectRefused(zerde.cbor, Capped, error.LengthOutOfBounds, &hex("a161629f01020304ff"));
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const input = if (Format == zerde.json) "[1,2,3]" else "\x83\x01\x02\x03";
        inline for (.{ zerde.ByteString, [3]u8 }) |T| {
            try std.testing.expectError(error.StringTooLong, Format.parseSliceWith(T, allocator, input, call, .{ .limits = .{ .max_string_len = 2 } }));
        }
    }
    // The count stops at the limit, before a later item is read.
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(zerde.ByteString, allocator, "[1,2,3,\"x\"]", call, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    // The smaller limit names the error.
    const read = zerde.json.parseSliceWith(Capped, allocator, "{\"b\":[1,2,3,4]}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } });
    try std.testing.expectError(error.StringTooLong, read);
    // A list whose length is stated and passes both is named as a byte string of that length is.
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Capped, allocator, "\xa1\x61b\x84\x01\x02\x03\x04", .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Capped, allocator, "\xa1\x61b\x44\x01\x02\x03\x04", .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
}

test "a diagnostic names the item of a byte list" {
    var diagnostic: zerde.Diagnostic = .{};
    const T = struct {
        b: zerde.ByteString,
        pub const serde = .{ .bytes = .base64 };
    };
    try std.testing.expectError(error.IntegerOverflow, zerde.parseSliceWithDiagnostics(zerde.json, T, allocator, "{\"b\":[1,256]}", &diagnostic, .{}, .{}));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try diagnostic.format(&out.writer, error.IntegerOverflow);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "b[1]") != null);
    try std.testing.expectEqual(@as(?usize, 8), diagnostic.location.offset);
    // A list that ends too soon is reported where it ends.
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.parseSliceWithDiagnostics(zerde.json, T, allocator, "{\"b\":[1,", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?usize, 8), diagnostic.location.offset);
}

test "a wire read of the largest list of bytes fits the size of a byte string, whichever limit holds it" {
    const Bounded = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .bytes = .base64, .fields = .{ .b = .{ .max_len = 1000 } } };
    };
    const Free = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .bytes = .base64 };
    };
    const items = comptime blk: {
        @setEvalBranchQuota(10_000);
        var text: [4 * 1000 - 1]u8 = undefined;
        for (&text, 0..) |*c, i| c.* = "255,"[i % 4];
        break :blk text;
    };
    const json = "{\"b\":[" ++ items ++ "]}";
    // A size needs a bound of the field or of the config (`max_len` or `max_string_len`); in the last case that bound is far
    // above what the input can hold, so `max_input_bytes` is what the size is computed from.
    inline for (.{ .{ Bounded, .{} }, .{ Free, .{ .limits = .{ .max_string_len = 1000 } } }, .{ Free, .{ .limits = .{ .max_string_len = 1 << 30, .max_input_bytes = json.len } } } }) |case| {
        const bound = comptime zerde.wire.sizes(.{ .whole = zerde.json }, case[0], .{}, case[1]);
        const used = try support.decodeWithin(zerde.json, case[0], bound, json, case[1]);
        try std.testing.expect(used >= 1000 and used <= bound.output);
    }
}

test "a byte order mark is before a whole text: a pull reader takes it, and a Raw item with one is not written" {
    var reader = try zerde.json.pullReader(allocator, python_bom, .{});
    defer reader.deinit();
    try std.testing.expect((try reader.next()).? == .map_begin);
    const T = struct { raw: zerde.json.Raw };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const value: T = .{ .raw = .{ .bytes = "\xef\xbb\xbf{\"a\":1}" } };
    try std.testing.expectError(error.UnexpectedToken, zerde.json.serializeCanonical(allocator, &out.writer, value, .{}, .{}));
    try std.testing.expectError(error.InvalidNumber, zerde.serialize(zerde.json, &out.writer, value));
}

// ---- the YAML document marker -----------------------------------------------------------------------------------------

test "a YAML root value on the line of `---` is read" {
    // PyYAML 6.0.5: yaml.safe_dump(V, explicit_start=True) for V = 7, "plain text", "two\nlines", b"hello" and, with
    // default_flow_style=True, [1, 2] and {"a": 1}; then "x\ny" with default_style='|'
    try expectRead(zerde.yaml, u8, 7, "--- 7\n...\n");
    try expectRead(zerde.yaml, []const u8, "plain text", "--- plain text\n...\n");
    try expectRead(zerde.yaml, []const u8, "two\nlines", "--- 'two\n\n  lines'\n");
    try expectRead(zerde.yaml, zerde.ByteString, .{ .bytes = "hello" }, "--- !!binary |\n  aGVsbG8=\n");
    try expectRead(zerde.yaml, []const u32, &.{ 1, 2 }, "--- [1, 2]\n");
    try expectRead(zerde.yaml, struct { a: u8 }, .{ .a = 1 }, "--- {a: 1}\n");
    try expectRead(zerde.yaml, []const u8, "x\ny", "--- |-\n  x\n  y\n");
}

// ---- long strings, line breaks and bytes in YAML ---------------------------------------------------------------------

const long_line = "The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.";
const some_lines = "first line\nsecond line\n\n  indented\nlast\n";
/// The 67 bytes 0, 3, 6, ... 198, which are not UTF-8.
const some_bytes = blk: {
    var bytes: [67]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = i * 3;
    break :blk bytes;
};
const Written = struct { long: []const u8, lines: []const u8, bytes: zerde.ByteString };
const Texts = struct { long: []const u8, lines: []const u8 };
const written: Written = .{ .long = long_line, .lines = some_lines, .bytes = .{ .bytes = &some_bytes } };
const texts: Texts = .{ .long = long_line, .lines = some_lines };

// PyYAML 6.0.5: yaml.safe_dump(doc) with doc = {"long": long_line, "lines": some_lines, "bytes": some_bytes}, and the same with
// default_style='"', '|' and '>' and with default_flow_style=True
const python_plain = "bytes: !!binary |\n  AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWo\n  q66xtLe6vcDDxg==\nlines: \"first line\\nsecond line\\n\\n  indented\\nlast\\n\"\nlong: The quick brown fox jumps over the lazy dog, and then it does so again and again\n  until the line is long.\n";
const python_double = "\"bytes\": !!binary |\n  AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWo\n  q66xtLe6vcDDxg==\n\"lines\": \"first line\\nsecond line\\n\\n  indented\\nlast\\n\"\n\"long\": \"The quick brown fox jumps over the lazy dog, and then it does so again and\\\n  \\ again until the line is long.\"\n";
const python_literal = "\"bytes\": !!binary |\n  AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWo\n  q66xtLe6vcDDxg==\n\"lines\": |\n  first line\n  second line\n\n    indented\n  last\n\"long\": |-\n  The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.\n";
const python_folded = "\"bytes\": !!binary |\n  AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWo\n  q66xtLe6vcDDxg==\n\"lines\": >\n  first line\n\n  second line\n\n    indented\n  last\n\"long\": >-\n  The quick brown fox jumps over the lazy dog, and then it does so again and again\n  until the line is long.\n";
const python_flow = "{bytes: !!binary \"AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWo\\n\\\n    q66xtLe6vcDDxg==\\n\", lines: \"first line\\nsecond line\\n\\n  indented\\nlast\\n\", long: 'The\n    quick brown fox jumps over the lazy dog, and then it does so again and again until\n    the line is long.'}\n";
// PyYAML 6.0.5: yaml.safe_dump({"k" * 130: 1, "two\nlines": 2})
const python_keys = "? kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk\n: 1\n? 'two\n\n  lines'\n: 2\n";
// js-yaml 4.1.0: dump({long, lines, bytes}), bytes a Buffer, and dump({long, lines}, {flowLevel: 0})
const js_block = "long: >-\n  The quick brown fox jumps over the lazy dog, and then it does so again and\n  again until the line is long.\nlines: |\n  first line\n  second line\n\n    indented\n  last\nbytes: !!binary >-\n  AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZyfoqWoq66xtLe6vcDDxg==\n";
const js_flow = "{long: 'The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.', lines: \"first line\\nsecond line\\n\\n  indented\\nlast\\n\"}\n";
// go-yaml 3.0.1: yaml.Marshal(map[string]any{"long": long, "lines": lines, "bytes": string(b)}), and of a struct with a []byte field
const go_map = "bytes: !!binary |\n    AAMGCQwPEhUYGx4hJCcqLTAzNjk8P0JFSEtOUVRXWl1gY2ZpbG9ydXh7foGEh4qNkJOWmZ\n    yfoqWoq66xtLe6vcDDxg==\nlines: |\n    first line\n    second line\n\n      indented\n    last\nlong: The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.\n";
const go_struct = "long: The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.\nlines: |\n    first line\n    second line\n\n      indented\n    last\nbytes:\n    - 0\n    - 3\n    - 6\n    - 9\n    - 12\n    - 15\n    - 18\n    - 21\n    - 24\n    - 27\n    - 30\n    - 33\n    - 36\n    - 39\n    - 42\n    - 45\n    - 48\n    - 51\n    - 54\n    - 57\n    - 60\n    - 63\n    - 66\n    - 69\n    - 72\n    - 75\n    - 78\n    - 81\n    - 84\n    - 87\n    - 90\n    - 93\n    - 96\n    - 99\n    - 102\n    - 105\n    - 108\n    - 111\n    - 114\n    - 117\n    - 120\n    - 123\n    - 126\n    - 129\n    - 132\n    - 135\n    - 138\n    - 141\n    - 144\n    - 147\n    - 150\n    - 153\n    - 156\n    - 159\n    - 162\n    - 165\n    - 168\n    - 171\n    - 174\n    - 177\n    - 180\n    - 183\n    - 186\n    - 189\n    - 192\n    - 195\n    - 198\n";
// serde_yaml 0.9.34: serde_yaml::to_string of a struct with the two strings and a &[u8] of the first three bytes, and of the lines
// alone. It writes no byte string: with serde_bytes the call fails.
const rust_struct = "long: The quick brown fox jumps over the lazy dog, and then it does so again and again until the line is long.\nlines: |\n  first line\n  second line\n\n    indented\n  last\nbytes:\n- 0\n- 3\n- 6\n";
const rust_lines = "|\n  first line\n  second line\n\n    indented\n  last\n";

test "what YAML encoders write for long strings, line breaks and bytes is read" {
    for ([_][]const u8{ python_plain, python_double, python_literal, python_folded, python_flow, js_block, go_map }) |input| {
        try expectRead(zerde.yaml, Written, written, input);
    }
    try expectRead(zerde.yaml, Written, written, go_struct);
    try expectRead(zerde.yaml, Texts, texts, js_flow);
    try expectRead(zerde.yaml, struct { long: []const u8, lines: []const u8, bytes: zerde.ByteString }, .{ .long = long_line, .lines = some_lines, .bytes = .{ .bytes = some_bytes[0..3] } }, rust_struct);
    try expectRead(zerde.yaml, []const u8, some_lines, rust_lines);
    try expectRead(zerde.yaml, zerde.SortedMap(u8), .{ .entries = &.{
        .{ .key = "two\nlines", .value = 2 },
        .{ .key = &@as([130]u8, @splat('k')), .value = 1 },
    } }, python_keys);
}

test "a root YAML block scalar with an indentation indicator is read as its writer means it" {
    // PyYAML 6.0.5: yaml.safe_dump(V, default_style="|") for V = " a\nb" and "\na\nb", with default_style=">" and, for the
    // first, with explicit_start=True
    try expectRead(zerde.yaml, []const u8, " a\nb", "|2-\n   a\n  b\n");
    try expectRead(zerde.yaml, []const u8, "\na\nb", "|2-\n\n  a\n  b\n");
    try expectRead(zerde.yaml, []const u8, " a\nb", ">2-\n   a\n  b\n");
    try expectRead(zerde.yaml, []const u8, "\na\nb", ">2-\n\n  a\n\n  b\n");
    try expectRead(zerde.yaml, []const u8, " a\nb", "--- |2-\n   a\n  b\n");
    // go-yaml 3.0.1: yaml.Marshal(" a\nb")
    try expectRead(zerde.yaml, []const u8, " a\nb", "|4-\n     a\n    b\n");
    // js-yaml 4.1.0: dump(V) for the two
    try expectRead(zerde.yaml, []const u8, " a\nb", "|2-\n   a\n  b\n");
    try expectRead(zerde.yaml, []const u8, "\na\nb", "|-\n\n  a\n  b\n");
}

test "a BSON integer field takes the double that JavaScript sends a large number as" {
    // bson 8.0.0 (npm): BSON.serialize({big: 2**40, neg: -(2**53), small: 5, half: 1.5})
    const input = hex("3800000001626967000000000000007042016e65670000000000000040c310736d616c6c00050000000168616c6600000000000000f83f00");
    const Nums = struct { big: u64, neg: i64, small: u8, half: f64 };
    const decoded = try zerde.parseSlice(zerde.bson, Nums, std.testing.allocator, &input);
    try std.testing.expectEqualDeep(Nums{ .big = 1 << 40, .neg = -(1 << 53), .small = 5, .half = 1.5 }, decoded);
    // A double that is not whole, and one past 2^53, are no integers; one that the field cannot hold overflows.
    try expectRefused(zerde.bson, struct { half: i64 }, error.UnexpectedType, &input);
    try expectRefused(zerde.bson, struct { big: u32 }, error.IntegerOverflow, &input);
    // {"a": 2^53 + 2}, a double, and {"a": NaN}.
    try expectRefused(zerde.bson, struct { a: u64 }, error.UnexpectedType, &hex("10000000016100010000000000404300"));
    try expectRefused(zerde.bson, struct { a: u64 }, error.UnexpectedType, &hex("10000000016100000000000000f87f00"));
}

test "what YAML encoders write raw outside the printable characters of YAML is read" {
    const Doc = struct { a: []const u8 };
    // goccy/go-yaml 1.19.2: yaml.Marshal(map[string]string{"a": "x\x7f\u0080\u009f\ufffe\uffffy"})
    try expectRead(zerde.yaml, Doc, .{ .a = "x\x7f\u{80}\u{9f}\u{fffe}\u{ffff}y" }, "a: x\x7f\u{80}\u{9f}\u{fffe}\u{ffff}y\n");
    // yaml-rust2 0.10.4: YamlEmitter::dump of a hash with the value "x\u{80}y", and with "x\u{fffe}y"
    try expectRead(zerde.yaml, Doc, .{ .a = "x\u{80}y" }, "---\na: x\u{80}y");
    try expectRead(zerde.yaml, Doc, .{ .a = "x\u{fffe}y" }, "---\na: x\u{fffe}y");
    // npm yaml 2.9.1: YAML.stringify({ a: "x\ufffey" }), and ({ a: "x\x80y" })
    try expectRead(zerde.yaml, Doc, .{ .a = "x\u{fffe}y" }, "a: x\u{fffe}y\n");
    try expectRead(zerde.yaml, Doc, .{ .a = "x\u{80}y" }, "a: \"x\u{80}y\"\n");
}
