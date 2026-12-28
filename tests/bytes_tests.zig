//! The serde option `bytes`: what JSON, which has no byte type, writes and reads for a byte string.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;

const Encoding = zerde.BytesEncoding;

/// `value` is written as `text` with `serde_cfg`, and `text` reads back as `value`.
fn expectBoth(value: anytype, text: []const u8, comptime serde_cfg: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, value, serde_cfg, .{});
    try std.testing.expectEqualStrings(text, out.written());
    try expectRead(@TypeOf(value), value, text, serde_cfg);
}

fn expectRead(comptime T: type, expected: T, text: []const u8, comptime serde_cfg: anytype) !void {
    const got = try zerde.parseSliceWith(zerde.json, T, allocator, text, serde_cfg, .{});
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(expected, got);
}

fn expectRefused(comptime T: type, expected: anyerror, text: []const u8, comptime serde_cfg: anytype) !void {
    try std.testing.expectError(expected, zerde.parseSliceWith(zerde.json, T, allocator, text, serde_cfg, .{}));
}

fn blob(comptime bytes: []const u8) zerde.ByteString {
    return .{ .bytes = bytes };
}

// The bytes fb ff: `+/8=` in base64, `-_8` in base64url.
const two = "\xfb\xff";

// ---- where the choice is stated --------------------------------------------------------------------------------------

const Key = struct {
    k: zerde.ByteString,
    pub const serde = .{ .bytes = .base64url };
};

test "a type that states base64url keeps it inside a message whose call states base64, in the read and in the write" {
    const Message = struct { key: Key, body: zerde.ByteString };
    try expectBoth(
        Message{ .key = .{ .k = blob(two) }, .body = blob(two) },
        "{\"key\":{\"k\":\"-_8\"},\"body\":\"+/8=\"}",
        .{ .bytes = .base64 },
    );
}

test "a field's choice comes before its type's, and the call's choice of a field before both" {
    const T = struct {
        a: zerde.ByteString,
        b: zerde.ByteString,
        pub const serde = .{ .bytes = .base64url, .fields = .{ .a = .{ .bytes = .list } } };
    };
    const value: T = .{ .a = blob(two), .b = blob(two) };
    try expectBoth(value, "{\"a\":[251,255],\"b\":\"-_8\"}", .{ .bytes = .base64 });
    try expectBoth(value, "{\"a\":\"+/8=\",\"b\":\"-_8\"}", .{ .fields = .{ .a = .{ .bytes = .base64 } } });
    // A field's option of the type holds against the call's choice for every type.
    try expectBoth(value, "{\"a\":[251,255],\"b\":\"-_8\"}", .{ .bytes = .string });
}

test "a choice reaches through optionals, arrays, lists, pointers and sorted maps, and an elem option goes to the items" {
    const Map = zerde.SortedMap([2]u8);
    const T = struct {
        optional: ?[2]u8,
        array: [1]zerde.ByteString,
        list: []const []const ?[2]u8,
        pointer: *const [2]u8,
        map: Map,
    };
    const inner = [_]?[2]u8{two.*};
    const outer = [_][]const ?[2]u8{&inner};
    const entries = [_]Map.Entry{.{ .key = "k", .value = two.* }};
    const pointed: [2]u8 = two.*;
    const value: T = .{ .optional = two.*, .array = .{blob(two)}, .list = &outer, .pointer = &pointed, .map = .{ .entries = &entries } };
    const WithType = struct {
        optional: ?[2]u8,
        array: [1]zerde.ByteString,
        list: []const []const ?[2]u8,
        pointer: *const [2]u8,
        map: Map,
        pub const serde = .{ .bytes = .base64url };
    };
    try expectBoth(
        WithType{ .optional = value.optional, .array = value.array, .list = value.list, .pointer = value.pointer, .map = value.map },
        "{\"optional\":\"-_8\",\"array\":[\"-_8\"],\"list\":[[\"-_8\"]],\"pointer\":\"-_8\",\"map\":{\"k\":\"-_8\"}}",
        .{},
    );
    const Items = struct {
        array: [1]zerde.ByteString,
        list: []const []const ?[2]u8,
        map: Map,
        pub const serde = .{ .fields = .{
            .array = .{ .elem = .{ .bytes = .list } },
            .list = .{ .elem = .{ .elem = .{ .bytes = .base64url } } },
            .map = .{ .elem = .{ .bytes = .base64 } },
        } };
    };
    try expectBoth(
        Items{ .array = value.array, .list = value.list, .map = value.map },
        "{\"array\":[[251,255]],\"list\":[[\"-_8\"]],\"map\":{\"k\":\"+/8=\"}}",
        .{ .bytes = .string },
    );
    // The call reaches items too, and the option of one of its fields goes to the elements of that field.
    try expectBoth(
        value,
        "{\"optional\":\"+/8=\",\"array\":[\"+/8=\"],\"list\":[[[251,255]]],\"pointer\":\"+/8=\",\"map\":{\"k\":\"+/8=\"}}",
        .{ .bytes = .base64, .fields = .{ .list = .{ .elem = .{ .elem = .{ .bytes = .list } } } } },
    );
}

test "an elem below an elem that states only bytes reaches items of arrays" {
    const T = struct {
        list: []const [1]zerde.ByteString,
        pub const serde = .{ .fields = .{ .list = .{ .elem = .{ .elem = .{ .bytes = .base64url } } } } };
    };
    try expectBoth(T{ .list = &.{.{blob(two)}} }, "{\"list\":[[\"-_8\"]]}", .{});
}

test "an elem that states only bytes bounds nothing, and one beside bounds keeps them" {
    const T = struct {
        list: []const zerde.ByteString,
        pub const serde = .{ .fields = .{ .list = .{ .elem = .{ .bytes = .base64url, .max_len = 2 } } } };
    };
    try expectBoth(T{ .list = &.{blob(two)} }, "{\"list\":[\"-_8\"]}", .{});
    try expectRefused(T, error.LengthOutOfBounds, "{\"list\":[\"AAAA\"]}", .{});
}

test "each option of an elem comes from the call, else from the type" {
    const T = struct {
        list: []const zerde.ByteString,
        pub const serde = .{ .bytes = .base64url, .fields = .{ .list = .{ .elem = .{ .min_len = 2, .max_len = 9 } } } };
    };
    const one = "{\"list\":[\"AA\"]}";
    const three = "{\"list\":[\"AAAA\"]}";
    try expectRefused(T, error.LengthOutOfBounds, one, .{ .fields = .{ .list = .{ .elem = .{ .max_len = 5 } } } });
    try expectRefused(T, error.LengthOutOfBounds, one, .{ .fields = .{ .list = .{ .elem = .{ .bytes = .base64, .max_len = 5 } } } });
    try expectRefused(T, error.LengthOutOfBounds, three, .{ .fields = .{ .list = .{ .elem = .{ .max_len = 2 } } } });
    try expectBoth(T{ .list = &.{blob(two)} }, "{\"list\":[\"-_8\"]}", .{ .fields = .{ .list = .{ .elem = .{ .max_len = 2 } } } });
}

test "a choice of a type does not reach into a struct or a union inside it" {
    const Flat = struct { b: zerde.ByteString };
    const Choice = union(enum) { b: zerde.ByteString };
    const Outer = struct {
        own: zerde.ByteString,
        flat: Flat,
        choice: []const Choice,
        pub const serde = .{ .bytes = .base64url };
    };
    try expectBoth(
        Outer{ .own = blob(two), .flat = .{ .b = blob(two) }, .choice = &.{.{ .b = blob(two) }} },
        "{\"own\":\"-_8\",\"flat\":{\"b\":\"+/8=\"},\"choice\":[{\"b\":\"+/8=\"}]}",
        .{ .bytes = .base64 },
    );
}

test "a union states the choice for its payloads, and a variant's option comes first" {
    const U = union(enum) {
        a: zerde.ByteString,
        b: [2]u8,
        pub const serde = .{ .bytes = .base64url, .fields = .{ .b = .{ .bytes = .list } } };
    };
    try expectBoth(U{ .a = blob(two) }, "{\"a\":\"-_8\"}", .{ .bytes = .base64 });
    try expectBoth(U{ .b = two.* }, "{\"b\":[251,255]}", .{ .bytes = .base64 });
}

test "the choice of the call reaches a value that no type holds" {
    try expectBoth(blob(two), "\"-_8\"", .{ .bytes = .base64url });
    try expectBoth(two.*, "[251,255]", .{ .bytes = .list });
    const list: []const zerde.ByteString = &.{blob(two)};
    try expectBoth(list, "[\"+/8=\"]", .{ .bytes = .base64 });
    // A SerdeConfig that states none is no choice of its own, on a type or in a call.
    const T = struct {
        b: [2]u8,
        pub const serde: zerde.SerdeConfig = .{};
    };
    try expectBoth(T{ .b = two.* }, "{\"b\":\"-_8\"}", zerde.SerdeConfig{ .bytes = .base64url });
}

// ---- the four choices -------------------------------------------------------------------------------------------------

test "a base64 read takes both alphabets, with and without padding, escaped or not" {
    inline for (.{ .base64, .base64url }) |choice| {
        for ([_][]const u8{ "\"+/8=\"", "\"+/8\"", "\"-_8=\"", "\"-_8\"", "\"+_8\"", "\"\\u002b\\/8\\u003d\"", "\"-_8\\u003d\"" }) |text| {
            try expectRead(zerde.ByteString, blob(two), text, .{ .bytes = choice });
        }
        try expectRead(zerde.ByteString, blob("\x00"), "\"AA==\"", .{ .bytes = choice });
        try expectRead(zerde.ByteString, blob("\x00"), "\"AA\\u003d\\u003d\"", .{ .bytes = choice });
        try expectRead(zerde.ByteString, blob(""), "\"\"", .{ .bytes = choice });
        // Padding that does not fill the last group, too much of it, a lone character, and the text of no alphabet.
        for ([_][]const u8{ "\"AA=\"", "\"+/8==\"", "\"AA===\"", "\"=\"", "\"A\"", "\"AAAAA\"", "\"AA=A\"", "\"A*==\"", "\"AA\\u003d\"", "\"\\u003d\"", "\"+/8\\u003d\\u003d\"", "\"A\\u002aAA\"" }) |text| {
            try expectRefused(zerde.ByteString, error.InvalidBytes, text, .{ .bytes = choice });
        }
    }
}

test "each choice reads a list too, and list reads nothing else" {
    inline for (.{ .string, .base64, .base64url, .list }) |choice| {
        try expectRead(zerde.ByteString, blob(two), "[251,255]", .{ .bytes = choice });
        try expectRead(zerde.ByteString, blob(""), "null", .{ .bytes = choice });
        try expectRefused([2]u8, error.UnexpectedType, "null", .{ .bytes = choice });
    }
    try expectRefused(zerde.ByteString, error.UnexpectedType, "\"-_8\"", .{ .bytes = .list });
    try expectRefused(zerde.ByteString, error.UnexpectedType, "7", .{ .bytes = .list });
    try expectRefused(zerde.ByteString, error.UnexpectedEndOfInput, "", .{ .bytes = .list });
}

test "a diagnostic names a list as what the list choice reads" {
    const T = struct { b: zerde.ByteString };
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.UnexpectedType, zerde.parseSliceWithDiagnostics(zerde.json, T, allocator, "{\"b\":\"AA\"}", &diagnostic, .{ .bytes = .list }, .{}));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try diagnostic.format(&out.writer, error.UnexpectedType);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "expected array, found string") != null);
}

test "the string choice refuses bytes that are not UTF-8, and the other choices write them" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, blob(two), .{ .bytes = .string }, .{}));
}

test "a string literal is text in JSON and needs no choice" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.json, &out.writer, "abc");
    try zerde.serializeWith(zerde.json, &out.writer, "abc", .{ .bytes = .base64 }, .{});
    const T = struct { name: *const [3:0]u8 };
    try zerde.serialize(zerde.json, &out.writer, T{ .name = "abc" });
    try std.testing.expectEqualStrings("\"abc\"\"abc\"{\"name\":\"abc\"}", out.written());
}

test "a ZON literal for a byte array is read into its own place, and one that does not decode is refused" {
    try std.testing.expectEqual([3]u8{ 'a', 0xff, '\n' }, try zerde.parseSlice(zerde.zon, [3]u8, allocator, "\"a\\xff\\n\""));
    try std.testing.expectError(error.LengthMismatch, zerde.parseSlice(zerde.zon, [2]u8, allocator, "\"a\\xff\\n\""));
    try std.testing.expectError(error.LengthMismatch, zerde.parseSlice(zerde.zon, [4]u8, allocator, "\"a\\xff\\n\""));
    // The parser of Zig says where the literal goes wrong, and hands on what comes before it.
    try std.testing.expectError(error.InvalidStringLiteral, zerde.parseSlice(zerde.zon, [1]u8, allocator, "\"a\\q\""));
}

// ---- the text of a UUID ----------------------------------------------------------------------------------------------

const uuid: [16]u8 = .{ 0x91, 0x91, 0x08, 0xf7, 0x52, 0xd1, 0x43, 0x20, 0x9b, 0xac, 0xf8, 0x47, 0xdb, 0x41, 0x48, 0xa8 };
const uuid_text = "\"919108f7-52d1-4320-9bac-f847db4148a8\"";

const Ids = struct {
    id: [16]u8,
    maybe: ?[16]u8,
    many: []const [16]u8,
    map: zerde.SortedMap([16]u8),
    ended: [16:0]u8,
    other: zerde.ByteString,

    pub const serde = .{ .bytes = .base64, .deny_unknown_fields = true, .fields = .{
        .id = .{ .bytes = .uuid },
        .maybe = .{ .bytes = .uuid },
        .many = .{ .max_len = 4, .elem = .{ .bytes = .uuid } },
        .map = .{ .max_len = 1, .elem = .{ .bytes = .uuid } },
        .ended = .{ .bytes = .uuid },
        .other = .{ .max_len = 4 },
    } };
};
const ids: Ids = .{
    .id = uuid,
    .maybe = uuid,
    .many = &.{ uuid, @splat(0) },
    .map = .{ .entries = &.{.{ .key = "a", .value = uuid }} },
    .ended = "\x91\x91\x08\xf7\x52\xd1\x43\x20\x9b\xac\xf8\x47\xdb\x41\x48\xa8".*,
    .other = .{ .bytes = two },
};
const ids_text = "{\"id\":" ++ uuid_text ++ ",\"maybe\":" ++ uuid_text ++ ",\"many\":[" ++ uuid_text ++
    ",\"00000000-0000-0000-0000-000000000000\"],\"map\":{\"a\":" ++ uuid_text ++ "},\"ended\":" ++ uuid_text ++ ",\"other\":\"+/8=\"}";

test "the uuid choice writes a [16]u8 as the text of a UUID, wherever it is stated" {
    try expectBoth(ids, ids_text, .{});
    try expectBoth(uuid, uuid_text, .{ .bytes = .uuid });
    const Of = struct {
        id: ?*const [16]u8,
        pub const serde = .{ .bytes = .uuid };
    };
    try expectBoth(Of{ .id = &uuid }, "{\"id\":" ++ uuid_text ++ "}", .{ .bytes = .base64 });
    try expectBoth(Of{ .id = null }, "{\"id\":null}", .{});
    const Untagged = union(enum) {
        id: [16]u8,
        number: u32,
        pub const serde = .{ .union_repr = .untagged, .bytes = .uuid };
    };
    try expectBoth([_]Untagged{ .{ .id = uuid }, .{ .number = 1 } }, "[" ++ uuid_text ++ ",1]", .{});
    try support.expectWindows(zerde.json, Ids, ids, .{}, .{});
    try support.expectJsonText("{\"id\":" ++ uuid_text ++ "}", Of{ .id = &uuid }, .{}, .{ .canonical = true });
    // CBOR has byte strings, and the choice adds no tag to them.
    try support.expectCborBytes("\x50" ++ uuid, uuid, .{ .bytes = .uuid }, .{});
    try support.expectWritesBack(zerde.cbor, Ids, ids, .{});
}

test "the uuid choice reads the one layout, in either case, and allocates nothing" {
    for ([_][]const u8{
        uuid_text,
        "\"919108F7-52D1-4320-9BAC-F847DB4148A8\"",
        "\"\\u0039\\u00319108f7-52d1-4320-9bac\\u002df847db4148a8\"",
    }) |text| {
        try std.testing.expectEqual(uuid, try zerde.parseSliceWith(zerde.json, [16]u8, std.testing.failing_allocator, text, .{ .bytes = .uuid }, .{}));
    }
    for ([_][]const u8{
        "\"\"",
        "\"{919108f7-52d1-4320-9bac-f847db4148a8}\"",
        "\"urn:uuid:919108f7-52d1-4320-9bac-f847db4148a8\"",
        "\"919108f752d143209bacf847db4148a8\"",
        "\"919108f7-52d1-4320-9bacf847db4148a8\"",
        "\"919108f7-52d1-4320-9bacf-847db4148a8\"",
        "\"919108f7-52d1-4320-9bac-f847db4148a\"",
        "\"919108f7-52d1-4320-9bac-f847db4148a80\"",
        "\"919108f7-52d1-4320-9bac-f847db4148ag\"",
        "\"kZEI91LRQyCbrPhH20FIqA==\"",
        "\"\\u007b919108f7-52d1-4320-9bac-f847db4148a8}\"",
    }) |text| try expectRefused([16]u8, error.InvalidUuid, text, .{ .bytes = .uuid });
    try expectRefused([16]u8, error.UnexpectedType, "null", .{ .bytes = .uuid });
    try expectRefused([16]u8, error.UnexpectedType, "7", .{ .bytes = .uuid });
    try std.testing.expectError(error.StringTooLong, zerde.parseSliceWith(zerde.json, [16]u8, allocator, uuid_text, .{ .bytes = .uuid }, .{ .limits = .{ .max_string_len = 35 } }));

    // A list is read as for every choice, until the call refuses it.
    const list = "[145,145,8,247,82,209,67,32,155,172,248,71,219,65,72,168]";
    try expectRead([16]u8, uuid, list, .{ .bytes = .uuid });
    try expectRefused([16]u8, error.UnexpectedType, list, .{ .bytes = .uuid, .deny_byte_lists = true });
    try expectRead([16]u8, uuid, uuid_text, .{ .bytes = .uuid, .deny_byte_lists = true });
}

test "wire.decode reads the text of a UUID into buffers of the stated size" {
    const cfg = .{ .limits = .{ .max_string_len = 64 } };
    const bound = comptime zerde.wire.sizes(.{ .whole = zerde.json }, Ids, .{ .deny_byte_lists = true }, cfg);
    _ = try support.decodeWithinAs(zerde.json, Ids, bound, ids_text, .{ .deny_byte_lists = true }, cfg);
    // No buffer at all for a UUID alone, whose digits can be escapes.
    const got = try zerde.wire.decode(zerde.json, ?[16]u8, &.{}, &.{}, 0, "\"\\u0039" ++ uuid_text[2..], .{ .bytes = .uuid }, .{});
    try std.testing.expectEqual(uuid, got.value.value);
}

test "a byte array of any length is read into its own place, from a string that has to be built too" {
    const T = struct {
        d: [600]u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const a: [800]u8 = @splat('A');
    const zeros: [600]u8 = @splat(0);
    const letters: [600]u8 = @splat('A');
    const half = "\x59\x01\x2c" ++ a[0..300];
    const cfg = .{ .limits = .{ .max_input_bytes = 8192 } };
    inline for (.{
        .{ zerde.json, .base64, "{\"d\":\"" ++ a ++ "\"}", zeros },
        .{ zerde.json, .base64, "{\"d\":\"\\u0041" ++ a[1..] ++ "\"}", zeros },
        .{ zerde.json, .string, "{\"d\":\"" ++ a[0..600] ++ "\"}", letters },
        .{ zerde.json, .string, "{\"d\":\"\\u0041" ++ a[1..600] ++ "\"}", letters },
        .{ zerde.cbor, .string, "\xa1\x61d\x59\x02\x58" ++ a[0..600], letters },
        .{ zerde.cbor, .string, "\xa1\x61d\x5f" ++ half ++ half ++ "\xff", letters },
    }) |case| {
        const serde_cfg = .{ .bytes = case[1] };
        // No buffer at all: the array is the only place that the bytes have.
        const got = try zerde.wire.decode(case[0], T, &.{}, &.{}, 0, case[2], serde_cfg, cfg);
        try std.testing.expectEqualSlices(u8, &@as([600]u8, case[3]), &got.value.d);
        const read = try zerde.parseSliceWith(case[0], [600]u8, std.testing.failing_allocator, case[2][if (case[0] == zerde.json) 5 else 3 .. case[2].len - @intFromBool(case[0] == zerde.json)], serde_cfg, cfg);
        try std.testing.expectEqualSlices(u8, &@as([600]u8, case[3]), &read);
    }
    // A string of another length is refused before a byte of it is written.
    inline for (.{ 599, 601 }) |len| {
        const text: [len]u8 = @splat('A');
        try std.testing.expectError(error.LengthMismatch, zerde.wire.decode(zerde.json, T, &.{}, &.{}, 0, "{\"d\":\"\\u0041" ++ text[1..] ++ "\"}", .{ .bytes = .string }, cfg));
        try std.testing.expectError(error.LengthMismatch, zerde.wire.decode(zerde.json, T, &.{}, &.{}, 0, "{\"d\":\"" ++ text ++ "\"}", .{ .bytes = .string }, cfg));
    }
}

// ---- resumable writes -------------------------------------------------------------------------------------------------

test "a write in windows puts out a list as the whole write does, and counts it for the nesting limit" {
    const T = struct { a: zerde.ByteString, b: [3]u8, c: zerde.ByteString };
    var all: [256]u8 = undefined;
    for (&all, 0..) |*byte, index| byte.* = @intCast(index);
    const value: T = .{ .a = .{ .bytes = &all }, .b = .{ 0, 10, 100 }, .c = blob("") };
    try support.expectWindows(zerde.json, T, value, .{ .bytes = .list }, .{});
    var stored = try support.writeCbor(value, .{}, .{ .deterministic = true });
    defer stored.deinit();
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try zerde.serializeWith(zerde.json, &whole.writer, value, .{ .bytes = .list }, .{});
    var render = zerde.resumable.Render(.{ .bytes = .list }).init();
    var window: [zerde.resumable.Render(.{ .bytes = .list }).min_window]u8 = undefined;
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(allocator);
    while (true) {
        const filled = try render.fill(stored.written(), &window);
        try rendered.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
    }
    // Deterministic CBOR keeps its keys in length-first order, which is that of these names.
    try std.testing.expectEqualStrings(whole.written(), rendered.items);
}

// ---- writers of every buffer size --------------------------------------------------------------------------------------

/// A writer with a buffer of the size it is given, which collects what it is handed.
const Collecting = struct {
    writer: std.Io.Writer,
    out: std.ArrayList(u8) = .empty,

    fn init(buffer: []u8) Collecting {
        return .{ .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Collecting = @fieldParentPtr("writer", writer);
        self.out.appendSlice(allocator, writer.buffered()) catch return error.WriteFailed;
        writer.end = 0;
        var taken: usize = 0;
        for (data, 0..) |bytes, index| {
            for (0..if (index == data.len - 1) splat else 1) |_| {
                self.out.appendSlice(allocator, bytes) catch return error.WriteFailed;
                taken += bytes.len;
            }
        }
        return taken;
    }
};

/// A whole write of `value` is `text` into a writer of each small buffer size, into one that grows, and into a fixed one of
/// exactly that size; a byte less there is `error.WriteFailed` with the start of the text in it.
fn expectThroughBuffers(comptime Format: type, value: anytype, text: []const u8, comptime serde_cfg: anytype) !void {
    var buffer: [40]u8 = undefined;
    for (0..buffer.len) |size| {
        var collecting: Collecting = .init(buffer[0..size]);
        defer collecting.out.deinit(allocator);
        try zerde.serializeWith(Format, &collecting.writer, value, serde_cfg, .{});
        try collecting.writer.flush();
        try std.testing.expectEqualStrings(text, collecting.out.items);
    }
    var grown: std.Io.Writer.Allocating = .init(allocator);
    defer grown.deinit();
    try zerde.serializeWith(Format, &grown.writer, value, serde_cfg, .{});
    try std.testing.expectEqualStrings(text, grown.written());
    const room = try allocator.alloc(u8, text.len);
    defer allocator.free(room);
    var exact = std.Io.Writer.fixed(room);
    try zerde.serializeWith(Format, &exact, value, serde_cfg, .{});
    try std.testing.expectEqualStrings(text, exact.buffered());
    var short = std.Io.Writer.fixed(room[0 .. text.len - 1]);
    try std.testing.expectError(error.WriteFailed, zerde.serializeWith(Format, &short, value, serde_cfg, .{}));
    try std.testing.expectEqualStrings(text[0..short.end], short.buffered());
}

test "a whole write puts out text and base64 the same through a writer of every buffer size" {
    const text = "\"a\"\n\tplain text that runs on past a small buffer\x01\\ and \"\"\n\n at the end\x1f";
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    try std.json.Stringify.value([_][]const u8{ text, "", "x" }, .{}, &expected.writer);
    try expectThroughBuffers(zerde.json, [_][]const u8{ text, "", "x" }, expected.written(), .{});

    var all: [40]u8 = undefined;
    for (&all, 0..) |*byte, index| byte.* = @truncate(index * 7);
    // Each length of the last group, after groups and without one.
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 38, 39, 40 }) |len| {
        inline for (.{ Encoding.base64, Encoding.base64url }, .{ std.base64.standard.Encoder, std.base64.url_safe_no_pad.Encoder }) |encoding, encoder| {
            var encoded: [64]u8 = undefined;
            var want: [66]u8 = undefined;
            const quoted = try std.fmt.bufPrint(&want, "\"{s}\"", .{encoder.encode(&encoded, all[0..len])});
            try expectThroughBuffers(zerde.json, zerde.ByteString{ .bytes = all[0..len] }, quoted, .{ .bytes = encoding });
        }
    }
}

test "a whole write puts out a ZON literal the same through a writer of every buffer size" {
    const text = "\\\"a\\\"\\n\\t\\x01\\x7f plain text that runs on past a small buffer \\x00\\x1f é 日本 \\xe2\\x80\\xa8 end";
    const value = "\"a\"\n\t\x01\x7f plain text that runs on past a small buffer \x00\x1f é 日本 \u{2028} end";
    try expectThroughBuffers(zerde.zon, @as([]const u8, value), "\"" ++ text ++ "\"", .{});
}

test "a whole write puts out TOML, YAML and JSON numbers the same through a writer of every buffer size" {
    const Kind = enum { plain, @"two \"words\"" };
    const Doc = struct {
        name: []const u8,
        on: bool,
        off: bool,
        kind: Kind,
        other: Kind,
        counts: []const i64,
        ratio: f64,
        @"odd key": u8,
    };
    const value: Doc = .{
        .name = "a \"b\"\x7f, then text that runs on past a small buffer \u{2028}",
        .on = true,
        .off = false,
        .kind = .plain,
        .other = .@"two \"words\"",
        .counts = &.{ 0, 7, 10, -10, 100, 1234567, std.math.minInt(i64) },
        .ratio = -0.000125,
        .@"odd key" = 200,
    };
    try expectThroughBuffers(zerde.toml, value, "name = \"a \\\"b\\\"\\u007f, then text that runs on past a small buffer \u{2028}\"\n" ++
        "on = true\noff = false\nkind = \"plain\"\nother = \"two \\\"words\\\"\"\n" ++
        "counts = [0, 7, 10, -10, 100, 1234567, -9223372036854775808]\nratio = -0.000125\n\"odd key\" = 200\n", .{});
    try expectThroughBuffers(zerde.yaml, value, "name: \"a \\\"b\\\"\\x7f, then text that runs on past a small buffer \\u2028\"\n" ++
        "\"on\": true\n\"off\": false\nkind: plain\nother: \"two \\\"words\\\"\"\n" ++
        "counts: [ 0, 7, 10, -10, 100, 1234567, -9223372036854775808 ]\nratio: -0.000125\n\"odd key\": 200", .{});
    try expectThroughBuffers(zerde.json, blob(&.{ 0, 9, 10, 99, 100, 101, 255 }), "[0,9,10,99,100,101,255]", .{ .bytes = .list });
}

// ---- hooks and value writers ------------------------------------------------------------------------------------------

const Hooked = struct {
    pub fn zerdeEncode(_: Hooked, encoder: anytype) anyerror!void {
        try encoder.writeBytes(two);
    }
    pub const serde = .{ .bytes = .base64url };
};

const Plain = struct {
    pub fn zerdeEncode(_: Plain, encoder: anytype) anyerror!void {
        try encoder.writeBytes(two);
    }
};

const Silent = struct {
    pub fn zerdeEncode(_: Silent, encoder: anytype) anyerror!void {
        try encoder.writeInt(1);
    }
};

test "an encode hook writes bytes as the choice that reaches its type says" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const T = struct {
        own: Hooked,
        call: Plain,
        // A choice of this type does not reach into the hook's type, as into any struct.
        pub const serde = .{ .bytes = .list };
    };
    try zerde.serializeWith(zerde.json, &out.writer, T{ .own = .{}, .call = .{} }, .{ .bytes = .base64 }, .{});
    try std.testing.expectEqualStrings("{\"own\":\"-_8\",\"call\":\"+/8=\"}", out.written());
    out.clearRetainingCapacity();
    try zerde.json.serializeCanonical(allocator, &out.writer, [_]Plain{.{}}, .{ .bytes = .list }, .{});
    try std.testing.expectEqualStrings("[[251,255]]", out.written());
    // A hook that writes no bytes needs no choice.
    out.clearRetainingCapacity();
    try zerde.serialize(zerde.json, &out.writer, Silent{});
    try std.testing.expectEqualStrings("1", out.written());
}

test "a value writer without bytes states no choice" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer writer.deinit();
    try writer.writeInt(1);
    try writer.finish();
    try std.testing.expectEqualStrings("1", out.written());
}

test "a value writer refuses a list of bytes that passes its container bound" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, .{ .bytes = .list, .max_container_bytes = 40 });
    defer writer.deinit();
    try writer.beginMap();
    try writer.writeText("k");
    const many: [20]u8 = @splat(200);
    try std.testing.expectError(error.ContainerTooLarge, writer.writeBytes(&many));
}

// ---- dynamic writes ---------------------------------------------------------------------------------------------------

test "a dynamic write to JSON writes bytes as it is told, canonical or not" {
    const value: zerde.Value = .{ .bytes = .{ .bytes = two, .allocated = false } };
    inline for (.{ .{ .base64, "\"+/8=\"" }, .{ .base64url, "\"-_8\"" }, .{ .list, "[251,255]" } }) |case| {
        inline for (.{ false, true }) |canonical| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .bytes = case[0], .canonical = canonical });
            try std.testing.expectEqualStrings(case[1], out.written());
        }
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .bytes = .string }));
    // Another format takes no option.
    out.clearRetainingCapacity();
    try zerde.value.serializeWith(allocator, zerde.cbor, &out.writer, value, .{});
    try std.testing.expectEqualSlices(u8, &.{ 0x42, 0xfb, 0xff }, out.written());
}

test "a dynamic list of bytes counts for the nesting limit, and a string does not" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var value: zerde.Value = .{ .bytes = .{ .bytes = "a", .allocated = false } };
    for (0..128) |_| {
        const items = try arena.allocator().dupe(zerde.Value, &.{value});
        value = .{ .array = items };
    }
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    inline for (.{ false, true }) |canonical| {
        try std.testing.expectError(error.JsonNestingTooDeep, zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .bytes = .list, .canonical = canonical }));
        try zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .bytes = .base64, .canonical = canonical });
    }
}

// ---- untagged unions and reflection -----------------------------------------------------------------------------------

test "a variant of bytes is an array under list, and a string under another choice" {
    const AsList = union(enum) {
        text: []const u8,
        bytes: zerde.ByteString,
        pub const serde = .{ .union_repr = .untagged, .bytes = .list };
    };
    try expectBoth(AsList{ .bytes = blob(two) }, "[251,255]", .{});
    try expectBoth(AsList{ .text = "a" }, "\"a\"", .{});
    const AsText = union(enum) {
        bytes: zerde.ByteString,
        list: []const u32,
        pub const serde = .{ .union_repr = .untagged };
    };
    // A list goes to the list variant, and not to the bytes, although a byte field reads one.
    try expectRead(AsText, .{ .list = &.{ 251, 255 } }, "[251,255]", .{ .bytes = .base64 });
    try expectBoth(AsText{ .bytes = blob(two) }, "\"+/8=\"", .{ .bytes = .base64 });
    // The choice of the struct around the union does not change the kind of its variants.
    const Around = struct {
        u: AsText,
        pub const serde = .{ .bytes = .list };
    };
    try expectBoth(Around{ .u = .{ .bytes = blob(two) } }, "{\"u\":\"-_8\"}", .{ .bytes = .base64url });
}

test "reflection tells the kinds of a variant as the format reads them" {
    const Kinds = zerde.DiagnosticKind;
    const U = union(enum) {
        bytes: [2]u8,
        number: u32,
        pub const serde = .{ .union_repr = .untagged };
    };
    const list = comptime zerde.reflect.variantKinds(zerde.json, U, .{ .bytes = .list });
    try std.testing.expect(list[0].contains(Kinds.array) and list[0].count() == 1);
    const text = comptime zerde.reflect.variantKinds(zerde.json, U, .{ .bytes = .base64 });
    try std.testing.expect(text[0].contains(Kinds.string) and text[0].count() == 1);
    // A format with byte strings, or with bytes that are always text, does not look at the choice.
    inline for (.{ zerde.cbor, zerde.bson }) |Format| {
        const kinds = comptime zerde.reflect.variantKinds(Format, U, .{ .bytes = .list });
        try std.testing.expect(kinds[0].contains(Kinds.bytes) and kinds[1].count() == 1);
    }
    const msgpack = comptime zerde.reflect.variantKinds(zerde.msgpack, U, .{});
    try std.testing.expect(msgpack[0].contains(Kinds.bytes) and msgpack[1].contains(Kinds.integer) and msgpack[1].count() == 1);
    // MessagePack writes an enum as its number, so a variant of one takes both there.
    const Level = union(enum) {
        level: enum { low, high },
        pub const serde = .{ .union_repr = .untagged };
    };
    try std.testing.expectEqual(@as(usize, 2), comptime zerde.reflect.variantKinds(zerde.msgpack, Level, .{})[0].count());
    try std.testing.expectEqual(@as(usize, 1), comptime zerde.reflect.variantKinds(zerde.cbor, Level, .{})[0].count());
    inline for (.{ zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        const kinds = comptime zerde.reflect.variantKinds(Format, U, .{ .bytes = .list });
        try std.testing.expect(kinds[0].contains(Kinds.string) and kinds[0].count() == 1);
    }
}

test "a format without a choice writes bytes as it did, whatever the type states" {
    const T = struct {
        b: zerde.ByteString,
        pub const serde = .{ .bytes = .list };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.zon, &out.writer, T{ .b = blob("a") });
    try std.testing.expectEqualStrings(".{.b=\"a\"}", out.written());
    try support.cborRoundTrip(T, .{ .b = blob("a") }, .{});
}
