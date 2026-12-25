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
