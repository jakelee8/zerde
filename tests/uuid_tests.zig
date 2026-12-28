//! `zerde.Uuid` in each format: the forms that zerde writes, what a read takes and refuses, and the UUIDs of a dynamic value.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const Uuid = zerde.Uuid;

/// The example of a version 4 UUID in RFC 9562, appendix A.3.
const id: Uuid = .{ .bytes = hex("919108f752d143209bacf847db4148a8") };
const id_text = "919108f7-52d1-4320-9bac-f847db4148a8";
const raw = id.bytes;

const At = struct {
    id: Uuid,

    pub const serde = .{ .deny_unknown_fields = true };
};
const Maybe = struct {
    id: ?Uuid,

    pub const serde = .{ .deny_unknown_fields = true };
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

fn expectRead(comptime Format: type, comptime T: type, expected: T, input: []const u8) !void {
    const got = try zerde.parseSlice(Format, T, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime Format: type, comptime T: type, expected: anyerror, input: []const u8) !void {
    if (zerde.parseSlice(Format, T, allocator, input)) |value| {
        zerde.free(allocator, value);
        return error.TestUnexpectedSuccess;
    } else |err| try std.testing.expectEqual(expected, err);
}

/// `value` is written as `bytes`, which read back as it.
fn expectBoth(comptime Format: type, bytes: []const u8, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(Format, &out.writer, value);
    try std.testing.expectEqualSlices(u8, bytes, out.written());
    try expectRead(Format, @TypeOf(value), value, bytes);
}

/// A BSON document of one member `id`: a binary of `subtype`.
fn binary(comptime subtype: u8, comptime data: []const u8) [data.len + 14]u8 {
    return .{ data.len + 14, 0, 0, 0, 0x05, 'i', 'd', 0, data.len, 0, 0, 0, subtype } ++ data[0..data.len].* ++ .{0};
}

test "a UUID has one text, which is read in either case and in no other form" {
    try std.testing.expectEqualStrings(id_text, &id.text());
    try std.testing.expectEqual(id, try Uuid.parse(id_text));
    try std.testing.expectEqual(id, try Uuid.parse("919108F7-52d1-4320-9BAC-F847DB4148a8"));
    // A digit in the place of each hyphen and a character that is no digit in the place of each digit.
    for (0..id_text.len) |at| {
        for ([_]u8{ 'g', '-', '0', ' ', '+', '_' }) |c| {
            var text = id_text.*;
            const same = if (text[at] == '-') c == '-' else std.ascii.isHex(c);
            text[at] = c;
            if (!same) try std.testing.expectError(error.InvalidUuid, Uuid.parse(&text));
        }
    }
    for ([_][]const u8{
        "",
        "{" ++ id_text ++ "}",
        "urn:uuid:" ++ id_text,
        "919108f752d143209bacf847db4148a8",
        id_text[0 .. id_text.len - 1],
        id_text ++ "0",
        "919108f75-2d1-4320-9bac-f847db4148a8",
        "919108f7-52d14320-9bac-f847db4148a80",
    }) |text| try std.testing.expectError(error.InvalidUuid, Uuid.parse(text));
}

test "each format writes a UUID in its own form for one, or as its text, and reads it back" {
    try expectBoth(zerde.cbor, "\xbf\x62id\xd8\x25\x50" ++ raw ++ "\xff", At{ .id = id });
    try expectBoth(zerde.bson, &binary(4, &raw), At{ .id = id });
    try expectBoth(zerde.msgpack, "\x81\xa2id\xc4\x10" ++ raw, At{ .id = id });
    try expectBoth(zerde.bin, &raw, At{ .id = id });
    try expectBoth(zerde.json, "{\"id\":\"" ++ id_text ++ "\"}", At{ .id = id });
    try expectBoth(zerde.toml, "id = \"" ++ id_text ++ "\"\n", At{ .id = id });
    try expectBoth(zerde.zon, ".{.id=\"" ++ id_text ++ "\"}", At{ .id = id });
    try support.expectWritesBack(zerde.yaml, At, .{ .id = id }, .{});
    inline for (.{ zerde.cbor, zerde.bson, zerde.msgpack, zerde.bin, zerde.json, zerde.yaml, zerde.zon }) |Format| {
        try support.expectWritesBack(Format, Maybe, .{ .id = id }, .{});
        try support.expectWritesBack(Format, Maybe, .{ .id = null }, .{});
    }
    try support.expectCborBytes("\x50" ++ raw, id, .{}, .{ .deterministic = true });
}

test "a UUID is read from its text in every format, and from bytes without a mark" {
    const Text = struct { id: []const u8 };
    inline for (.{ zerde.cbor, zerde.bson, zerde.msgpack }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, Text{ .id = id_text });
        try expectRead(Format, At, .{ .id = id }, out.written());
        out.clearRetainingCapacity();
        try zerde.serialize(Format, &out.writer, Text{ .id = id_text ++ "0" });
        try expectRefused(Format, At, error.InvalidUuid, out.written());
    }
    try expectRead(zerde.cbor, Uuid, id, "\x50" ++ raw);
    // The tag of a `Uint8Array`, tag 55799 around either, and a string in chunks.
    try expectRead(zerde.cbor, Uuid, id, "\xd8\x40\x50" ++ raw);
    try expectRead(zerde.cbor, Uuid, id, "\xd9\xd9\xf7\xd8\x25\x50" ++ raw);
    try expectRead(zerde.cbor, Uuid, id, "\xd8\x25\x5f\x48" ++ raw[0..8] ++ "\x48" ++ raw[8..] ++ "\xff");
    try expectRead(zerde.cbor, Uuid, id, "\x7f\x64" ++ id_text[0..4] ++ "\x78\x20" ++ id_text[4..] ++ "\xff");
    try expectRead(zerde.bson, At, .{ .id = id }, &binary(0, &raw));
    try expectRead(zerde.bson, At, .{ .id = id }, &binary(2, "\x10\x00\x00\x00" ++ raw));
    // Escapes are decoded before the length is counted.
    try expectRead(zerde.json, Uuid, id, "\"\\u0039" ++ id_text[1..] ++ "\"");
}

test "what a read of a UUID refuses" {
    inline for (.{
        .{ error.InvalidUuid, "\xd8\x25\x4f" ++ raw[0..15] },
        .{ error.InvalidUuid, "\x51" ++ raw ++ "\x00" },
        .{ error.InvalidUuid, "\x5f\x41\x00\xff" },
        .{ error.InvalidUuid, "\x7f\x78\x24" ++ id_text ++ "\x61" ++ "0\xff" },
        .{ error.UnexpectedType, "\xd8\x25\x78\x24" ++ id_text },
        .{ error.UnexpectedTag, "\xc2\x50" ++ raw },
        .{ error.UnexpectedType, "\x90" ++ raw },
        .{ error.UnexpectedType, "\xf6" },
        .{ error.UnexpectedEndOfInput, "\xd8\x25" },
        .{ error.UnexpectedEndOfInput, "\x50" ++ raw[0..15] },
    }) |case| try expectRefused(zerde.cbor, Uuid, case[0], case[1]);
    // The old subtype 3, whose bytes have more than one order, an MD5 and a subtype of a user.
    inline for (.{ 1, 3, 5, 0x80 }) |subtype| try expectRefused(zerde.bson, At, error.UnexpectedType, &binary(subtype, &raw));
    try expectRefused(zerde.bson, At, error.InvalidUuid, &binary(4, raw[0..15]));
    try expectRefused(zerde.bson, At, error.InvalidUuid, &binary(0, &(raw ++ .{0})));
    try expectRefused(zerde.msgpack, Uuid, error.InvalidUuid, "\xc4\x0f" ++ raw[0..15]);
    try expectRefused(zerde.msgpack, Uuid, error.UnexpectedType, "\xc0");
    try expectRefused(zerde.bin, Uuid, error.UnexpectedEndOfInput, raw[0..15]);
    try expectRefused(zerde.json, Uuid, error.InvalidUuid, "\"{" ++ id_text ++ "}\"");
    try expectRefused(zerde.json, Uuid, error.UnexpectedToken, "null");
    try expectRefused(zerde.yaml, Uuid, error.InvalidUuid, "\"919108f7\"\n");
    // A `[16]u8` stays bytes: it takes no tag of a UUID.
    try expectRefused(zerde.cbor, [16]u8, error.UnexpectedTag, "\xd8\x25\x50" ++ raw);
}

test "a UUID in the binary format is one item" {
    const Two = struct { a: Uuid, b: Uuid };
    const input = raw ++ raw;
    // The struct is an item too.
    try std.testing.expectEqualDeep(Two{ .a = id, .b = id }, try zerde.parseSliceWith(zerde.bin, Two, allocator, &input, .{}, .{ .limits = .{ .max_items = 3 } }));
    try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(zerde.bin, Two, allocator, &input, .{}, .{ .limits = .{ .max_items = 2 } }));
}

test "a strict CBOR read takes the bytes of a UUID alone, whole and in chunks" {
    const read = support.chunk_read;
    try support.expectChunked(At, .{}, read, .{ .id = id });
    try support.expectChunked(Maybe, .{}, read, .{ .id = id });
    try support.expectChunked(Maybe, .{}, read, .{ .id = null });
    try support.expectChunked([]const Uuid, .{}, read, &.{ id, .{ .bytes = @splat(0) } });
    inline for (.{
        .{ error.UnexpectedTag, "\xd8\x25\x50" ++ raw },
        .{ error.UnexpectedType, "\x78\x24" ++ id_text },
        .{ error.InvalidUuid, "\x4f" ++ raw[0..15] },
        .{ error.InvalidUuid, "\x51" ++ raw ++ "\x00" },
        .{ error.UnexpectedType, "\x00" },
    }) |case| try support.expectRefusedInChunks(Uuid, .{}, read, case[0], case[1]);
}

test "a resumable write puts a UUID out whole, and a wire layout holds its bytes" {
    const T = struct {
        id: Uuid,
        many: []const Uuid,
        maybe: ?Uuid,

        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .many = .{ .max_len = 2 } } };
    };
    const value: T = .{ .id = id, .many = &.{ .{ .bytes = @splat(0xff) }, id }, .maybe = id };
    try support.expectWindows(zerde.json, T, value, .{}, .{});
    try support.expectWindows(zerde.cbor, T, value, .{}, .{});
    try support.expectWindows(zerde.cbor, T, value, .{}, .{ .deterministic = true });
    try std.testing.expectEqual(zerde.reflect.Kind.uuid, zerde.reflect.kindOf(Uuid));
    try std.testing.expect(zerde.wire.Wire(Uuid) == [16]u8);
    _ = try support.expectWireChunks(T, .{}, support.chunk_read, value);

    // A read of each spelling into buffers of the size that it states, and back.
    const cfg = .{ .limits = .{ .max_items = 16, .max_input_bytes = 4096 } };
    inline for (.{ zerde.cbor, zerde.json }) |Format| {
        const bound = comptime zerde.wire.sizes(.{ .whole = Format }, T, .{}, cfg);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        _ = try support.decodeWithin(Format, T, bound, out.written(), cfg);
    }
    var region: support.Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[1024..]);
    const w = try support.toWire(T, arena.allocator(), region.memory(), value);
    try std.testing.expectEqual(raw, w.id);
    var plain: std.heap.ArenaAllocator = .init(allocator);
    defer plain.deinit();
    try std.testing.expectEqualDeep(value, try zerde.wire.fromWire(T, null, plain.allocator(), region.memory(), w));
}

test "a diagnostic of a UUID names the kinds that its format takes" {
    const Kind = zerde.DiagnosticKind;
    inline for (.{
        .{ zerde.cbor, "\xa1\x62id\x01", &[_]Kind{ .string, .bytes, .tag }, error.UnexpectedType },
        .{ zerde.json, "{\"id\":1}", &[_]Kind{.string}, error.UnexpectedToken },
    }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(case[3], zerde.parseSliceWithDiagnostics(case[0], At, allocator, case[1], &diagnostic, .{}, .{}));
        try std.testing.expectEqual(@TypeOf(diagnostic.detail.type_mismatch.expected).initMany(case[2]), diagnostic.detail.type_mismatch.expected);
    }
}

fn expectValue(comptime Format: type, expected: []const u8, value: zerde.Value, comptime cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.value.serializeWith(allocator, Format, &out.writer, value, cfg);
    try std.testing.expectEqualSlices(u8, expected, out.written());
}

test "a dynamic value keeps the UUIDs of CBOR and BSON, and writes them in every format" {
    var value = try zerde.value.parseSlice(zerde.bson, allocator, &binary(4, &raw));
    defer value.deinit(allocator);
    var tagged = try zerde.value.parseSlice(zerde.cbor, allocator, "\xa1\x62id\xd9\xd9\xf7\xd8\x25\x50" ++ raw);
    defer tagged.deinit(allocator);
    try std.testing.expectEqual(id, value.object[0].value.uuid);
    try std.testing.expect(value.eql(tagged));
    try std.testing.expect(!value.object[0].value.eql(.{ .uuid = .{ .bytes = @splat(0) } }));

    try expectValue(zerde.bson, &binary(4, &raw), value, .{});
    try expectValue(zerde.cbor, "\xa1\x62id\xd8\x25\x50" ++ raw, value, .{});
    try expectValue(zerde.cbor, "\xa1\x62id\x50" ++ raw, value, .{ .deterministic = true });
    try expectValue(zerde.msgpack, "\x81\xa2id\xc4\x10" ++ raw, value, .{});
    try expectValue(zerde.json, "{\"id\":\"" ++ id_text ++ "\"}", value, .{ .bytes = .base64 });
    try expectValue(zerde.json, "{\"id\":\"" ++ id_text ++ "\"}", value, .{ .bytes = .base64, .canonical = true });
    try expectValue(zerde.toml, "id = \"" ++ id_text ++ "\"\n", value, .{});
    try expectValue(zerde.zon, ".{.id=\"" ++ id_text ++ "\"}", value, .{});
    try expectValue(zerde.yaml, "\"id\": \"" ++ id_text ++ "\"", value, .{});

    // One that has not 16 bytes is an error, and the old subtype 3 stays an item of BSON's own.
    try std.testing.expectError(error.InvalidUuid, zerde.value.parseSlice(zerde.cbor, allocator, "\xd8\x25\x41\x00"));
    try std.testing.expectError(error.InvalidUuid, zerde.value.parseSlice(zerde.bson, allocator, &binary(4, "\x00")));
    var old = try zerde.value.parseSlice(zerde.bson, allocator, &binary(3, &raw));
    defer old.deinit(allocator);
    try std.testing.expect(old.object[0].value == .native);
    // A native item of a UUID is refused, as the variant holds it.
    var entries = [_]zerde.value.Entry{.{ .key = .{ .bytes = "id", .allocated = false }, .value = .{ .native = .{ .bytes = "\x10\x00\x00\x00\x04" ++ raw, .allocated = false, .kind = .{ .bson = 5 } } } }};
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidNative, zerde.value.serialize(zerde.bson, &out.writer, .{ .object = &entries }));
}
