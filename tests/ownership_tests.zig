//! Who owns the memory of a value, on success and on failure.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const expectJsonError = support.expectJsonError;
const wire = support.wire;
const Region = support.Region;
const expectAnyError = support.expectAnyError;
const moving_allocator = support.moving_allocator;

// ---- review fixes: leaks on failure, chunk bounds -----------------------------------------------------------------

fn parseListOfText(gpa: std.mem.Allocator, input: []const u8) !void {
    const parsed = try zerde.json.parseSlice(struct { b: []const []const u8, n: u8 }, gpa, input);
    zerde.free(gpa, parsed);
}

fn parseCborListOfText(gpa: std.mem.Allocator, input: []const u8) !void {
    const parsed = try zerde.cbor.parseSlice(struct { b: []const []const u8, n: u8 }, gpa, input);
    zerde.free(gpa, parsed);
}

test "a slice of strings leaks nothing when an allocation fails in the middle" {
    try std.testing.checkAllAllocationFailures(moving_allocator, parseListOfText, .{"{\"b\":[\"p\",\"q\",\"r\"],\"n\":1}"});
    try std.testing.checkAllAllocationFailures(moving_allocator, parseCborListOfText, .{&[_]u8{ 0xa2, 0x61, 'b', 0x9f, 0x61, 'p', 0x61, 'q', 0xff, 0x61, 'n', 0x01 }});
}

test "a decode hook that stops short frees what it built" {
    const Early = struct {
        text: []const u8,

        pub fn zerdeDecode(gpa: std.mem.Allocator, reader: anytype) anyerror!@This() {
            _ = (try reader.next()) orelse return error.UnexpectedEndOfInput; // [
            const first = (try reader.next()) orelse return error.UnexpectedEndOfInput;
            return .{ .text = try gpa.dupe(u8, first.text) };
        }

        pub fn zerdeFree(self: @This(), gpa: std.mem.Allocator) void {
            gpa.free(self.text);
        }
    };
    try expectJsonError(struct { e: Early }, error.HookIncomplete, "{\"e\":[\"ab\",\"c\"]}");
}

test "a chunked string is refused at its bound before it is joined" {
    const Capped = struct {
        s: []const u8,
        pub const serde = .{ .fields = .{ .s = .{ .max_len = 2 } } };
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x7f });
    for (0..64) |_| try input.appendSlice(allocator, &.{ 0x64, 'a', 'b', 'c', 'd' });
    try input.append(allocator, 0xff);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Capped, failing.allocator(), input.items));
    try std.testing.expect(failing.allocated_bytes <= 16);
    // Bytes too.
    const CappedBytes = struct {
        b: zerde.ByteString,
        pub const serde = .{ .fields = .{ .b = .{ .max_len = 2 } } };
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, &.{ 0xa1, 0x61, 'b', 0x5f });
    for (0..64) |_| try bytes.appendSlice(allocator, &.{ 0x44, 1, 2, 3, 4 });
    try bytes.append(allocator, 0xff);
    var failing_bytes = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(CappedBytes, failing_bytes.allocator(), bytes.items));
    try std.testing.expect(failing_bytes.allocated_bytes <= 16);
    // Within the bound a chunked string is read, and max_string_len still applies.
    const ok = try zerde.cbor.parseSlice(Capped, allocator, &.{ 0xa1, 0x61, 's', 0x7f, 0x61, 'a', 0x61, 'b', 0xff });
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualStrings("ab", ok.s);
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Capped, allocator, &.{ 0xa1, 0x61, 's', 0x7f, 0x62, 'a', 'b', 0xff }, .{}, .{ .limits = .{ .max_string_len = 1 } }));
}

test "a writer refuses text that is not UTF-8 in either format, so its output reads back" {
    const Text = struct { s: []const u8 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "ok\xc3" }, .{}, .{}));
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    // A key is text too.
    const Keyed2 = struct {
        f: u8,
        pub const serde = .{ .fields = .{ .f = .{ .rename = "k" } } };
    };
    try zerde.serializeWith(zerde.json, &out.writer, Keyed2{ .f = 1 }, .{}, .{});
    // The value writers and encode hooks too.
    var cbor = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer cbor.deinit();
    try std.testing.expectError(error.InvalidUtf8, cbor.writeText("\xed\xa0\x80"));
    var json = zerde.json.valueWriter(allocator, &out.writer, .{});
    defer json.deinit();
    try std.testing.expectError(error.InvalidUtf8, json.writeText("\xc0\xaf"));
    // Valid multi-byte text passes.
    try zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "h\xc3\xa9 \xe2\x82\xac" }, .{}, .{});
    try zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "h\xc3\xa9 \xe2\x82\xac" }, .{}, .{});
}

// ---- One owner for every value: defaults, a failing end of input, aliased strings, sentinels, unnamed enum values -----------------

/// The formats whose structs name their fields, with an object that names none.
const named_formats = .{
    .{ zerde.json, "{}" },
    .{ zerde.cbor, "\xa0" },
    .{ zerde.msgpack, "\x80" },
    .{ zerde.bson, "\x05\x00\x00\x00\x00" },
    .{ zerde.toml, "" },
    .{ zerde.yaml, "" },
    .{ zerde.zon, ".{}" },
};

const DefaultsInner = struct { label: []const u8 = "inner", names: []const []const u8 = &.{ "x", "yy" } };

const default_number: u32 = 7;

const Defaults = struct {
    name: []const u8 = "none",
    empty: []const u8 = "",
    tags: []const []const u8 = &.{ "a", "bc" },
    pair: [2][]const u8 = .{ "l", "r" },
    number: *const u32 = &default_number,
    inner: DefaultsInner = .{ .label = "given" },
    maybe: ?[]const u8 = "some",
    list: []const DefaultsInner = &.{ .{}, .{ .label = "two" } },
};

test "a default is an owned copy, which free releases, in every format that names its fields" {
    inline for (named_formats) |case| {
        const value = try zerde.parseSlice(case[0], Defaults, allocator, case[1]);
        defer zerde.free(allocator, value);
        try std.testing.expectEqualDeep(Defaults{}, value);
    }
}

fn readRefused(comptime Format: type, comptime T: type, comptime expected: anyerror, comptime input: []const u8) fn (std.mem.Allocator) anyerror!void {
    return struct {
        fn run(failing: std.mem.Allocator) anyerror!void {
            if (zerde.parseSlice(Format, T, failing, input)) |_| return error.TestUnexpectedResult else |err| {
                if (err == error.OutOfMemory) return err;
                try std.testing.expectEqual(expected, err);
            }
        }
    }.run;
}

fn readDefaults(failing: std.mem.Allocator, input: []const u8) !void {
    const value = try zerde.parseSlice(zerde.json, Defaults, failing, input);
    zerde.free(failing, value);
}

test "a read that fails releases the defaults it filled, and so does each allocation that fails" {
    const items = []const Defaults;
    try std.testing.checkAllAllocationFailures(moving_allocator, readRefused(zerde.json, items, error.UnexpectedToken, "[{},5]"), .{});
    try std.testing.checkAllAllocationFailures(moving_allocator, readRefused(zerde.cbor, items, error.UnexpectedType, "\x82\xa0\x05"), .{});
    try std.testing.checkAllAllocationFailures(moving_allocator, readDefaults, .{"{}"});
}

const TextAndDefault = struct { s: []const u8, d: []const u8 = "default" };

test "input after the value is an error that leaks nothing, through every entry point" {
    const cases = .{
        .{ zerde.json, "{\"s\":\"abc\"} x" },
        .{ zerde.cbor, "\xa1\x61s\x63abc\x00" },
        .{ zerde.msgpack, "\x81\xa1s\xa3abc\x00" },
        .{ zerde.bson, "\x10\x00\x00\x00\x02s\x00\x04\x00\x00\x00abc\x00\x00\x00" },
        .{ zerde.bin, "\x03abc\x01d\x00" },
        .{ zerde.toml, "s = \"abc\"\n]" },
        .{ zerde.yaml, "s: [abc\n" },
        .{ zerde.zon, ".{ .s = \"abc\" } x" },
    };
    inline for (cases) |case| {
        const Format = case[0];
        const input: []const u8 = case[1];
        var diagnostic: zerde.Diagnostic = .{};
        try expectAnyError(zerde.parseSlice(Format, TextAndDefault, allocator, input));
        try expectAnyError(zerde.parseSliceWithDiagnostics(Format, TextAndDefault, allocator, input, &diagnostic, .{}, .{}));
        try expectAnyError(Format.parseSlice(TextAndDefault, allocator, input));
        var reader: std.Io.Reader = .fixed(input);
        try expectAnyError(zerde.deserialize(Format, TextAndDefault, allocator, &reader));
        reader = .fixed(input);
        try expectAnyError(zerde.deserializeWithDiagnostics(Format, TextAndDefault, allocator, &reader, &diagnostic, .{}, .{}));
        reader = .fixed(input);
        try expectAnyError(Format.deserialize(TextAndDefault, allocator, &reader));
        if (Format != zerde.bin) {
            try expectAnyError(zerde.value.parseSlice(Format, allocator, input));
            reader = .fixed(input);
            try expectAnyError(zerde.value.deserialize(Format, allocator, &reader));
        }
    }
}

test "a dynamic value releases an item that its list cannot hold" {
    const read = struct {
        fn run(failing: std.mem.Allocator) !void {
            var value = try zerde.value.parseSlice(zerde.json, failing, "[\"a\",[\"b\"],{\"c\":\"d\"}]");
            value.deinit(failing);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(moving_allocator, read, .{});
}

test "an aliased string or map key with escapes outlives the document it was read from" {
    const T = struct { s: []const u8, m: zerde.SortedMap([]const u8) };
    const cases = .{
        .{ zerde.toml, "s = \"a\\u0041\\n\"\n[m]\n\"k\\u0041\" = \"v\\u0041\"\n" },
        .{ zerde.yaml, "s: \"aA\\n\"\nm:\n  \"kA\\t\": \"vA\\t\"\n" },
    };
    inline for (cases, .{ "", "\t" }) |case, end| {
        // The arena takes each block back, so the bytes of a freed document are written over.
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const value = try zerde.parseSliceAliased(case[0], T, arena, case[1]);
        for (0..64) |_| @memset(try arena.alloc(u8, 32), 0x5a);
        try std.testing.expectEqualStrings("aA\n", value.s);
        try std.testing.expectEqual(@as(usize, 1), value.m.entries.len);
        try std.testing.expectEqualStrings("kA" ++ end, value.m.entries[0].key);
        try std.testing.expectEqualStrings("vA" ++ end, value.m.entries[0].value);
    }
}

test "an aliased read copies a string into a field the caller may write to" {
    const T = struct { s: []u8, c: []const u8 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var input = "{\"s\":\"abc\",\"c\":\"def\"}".*;
    const value = try zerde.parseSliceAliased(zerde.json, T, arena_state.allocator(), &input);
    value.s[0] = 'X';
    try std.testing.expectEqualStrings("Xbc", value.s);
    try std.testing.expectEqual(@as(u8, 'a'), input[6]);
    try std.testing.expectEqual(@intFromPtr(&input) + 16, @intFromPtr(value.c.ptr));
}

test "a wire read of a writable string field keeps the span, so the regions of the documented sizes hold it" {
    const T = struct {
        s: []u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const read = .{ .limits = .{ .max_input_bytes = 64, .max_string_len = 32 } };
    const sizes = comptime wire.sizes(.{ .whole = zerde.cbor }, T, .{}, read);
    var region: Region = .{};
    const input = "\xa1\x61s\x65hello";
    @memcpy(region.bytes[0..input.len], input);
    const at = 1024;
    var scratch: [sizes.scratch]u8 = undefined;
    const decoded = try wire.decode(zerde.cbor, T, region.bytes[at..][0..sizes.output], &scratch, region.base(), region.bytes[0..input.len], .{}, read);
    try std.testing.expectEqualStrings("hello", try region.memory().bytesOf(decoded.value.s));
    // The span names the input's own bytes: a copy would take output that no size counts.
    try std.testing.expectEqual(@as(u32, input.len - 5), decoded.value.s.offset);
}

test "a hooked wire type takes a string default in a borrowing read" {
    const Inner = struct { a: u8, name: []const u8 = "default" };
    const Holder = struct { inner: wire.Hooked(Inner) };
    var region: Region = .{};
    const input = "{\"inner\":{\"a\":3}}";
    @memcpy(region.bytes[0..input.len], input);
    var fixed = std.heap.FixedBufferAllocator.init(region.bytes[input.len..]);
    var d = try zerde.json.sliceDeserializer(fixed.allocator(), region.bytes[0..input.len], .{});
    defer d.deinit(fixed.allocator());
    d.can_borrow_strings = true;
    const memory = region.memory();
    d.wire_memory = &memory;
    const holder = try zerde.typed.deserialize(Holder, fixed.allocator(), &d, .{});
    try std.testing.expectEqualStrings("default", try region.memory().bytesOf(holder.inner.value.name));
}

test "a read writes the sentinel of an array" {
    const T = struct {
        a: [3:0]u8,
        b: [2:7]u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const input = "\xa2\x61a\x43\x01\x02\x03\x61b\x82\x01\x02";
    var dest: [2]T = undefined;
    @memset(std.mem.asBytes(&dest), 0x5a);
    dest[0] = try zerde.parseSlice(zerde.cbor, T, allocator, input);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var decoder = zerde.resumable.Decoder(T, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }).init(.{}, arena_state.allocator());
    _ = try decoder.feed(input[0..6]);
    _ = try decoder.feed(input[6..]);
    dest[1] = try decoder.finish();
    for (dest) |value| {
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0 }, @as(*const [4]u8, @ptrCast(&value.a)));
        try std.testing.expectEqualSlices(u32, &.{ 1, 2, 7 }, @as(*const [3]u32, @ptrCast(&value.b)));
    }
}

const OpenEnum = enum(u8) { a, _ };

test "a value without a name is written as its number and reads back, in every format" {
    const T = struct { e: OpenEnum, list: []const OpenEnum };
    const value: T = .{ .e = @fromBackingInt(7), .list = &.{ .a, @fromBackingInt(200) } };
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        const back = try zerde.parseSlice(Format, T, allocator, out.written());
        defer zerde.free(allocator, back);
        try std.testing.expectEqualDeep(value, back);
    }
    // A strict read takes the number of a value without a name, and only the name of one that has it.
    try std.testing.expectEqual(@as(OpenEnum, @fromBackingInt(7)), try zerde.cbor.parseSliceWith(OpenEnum, allocator, "\x07", .{}, strict));
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(OpenEnum, allocator, "\x00", .{}, strict));
    try std.testing.expectError(error.InvalidEnumTag, zerde.zon.parseSlice(enum(u8) { a }, allocator, "7"));
}

test "an enum written as its number refuses a name in MessagePack and ZON too" {
    const Coded = enum(u8) {
        a,
        pub const serde = .{ .enum_repr = .integer };
    };
    try std.testing.expectError(error.UnexpectedType, zerde.msgpack.parseSlice(Coded, allocator, "\xa1a"));
    try std.testing.expectError(error.UnexpectedType, zerde.zon.parseSlice(Coded, allocator, ".a"));
    try std.testing.expectEqual(Coded.a, try zerde.msgpack.parseSlice(Coded, allocator, "\x00"));
    try std.testing.expectEqual(Coded.a, try zerde.zon.parseSlice(Coded, allocator, "0"));
}

test "an untagged union reads a value without a name into its non-exhaustive enum" {
    const Alone = union(enum) {
        flag: bool,
        code: OpenEnum,
        pub const serde = .{ .union_repr = .untagged };
    };
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        for ([_]Alone{ .{ .code = @fromBackingInt(7) }, .{ .code = .a }, .{ .flag = true } }) |value| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try zerde.serialize(Format, &out.writer, value);
            try std.testing.expectEqual(value, try zerde.parseSlice(Format, Alone, allocator, out.written()));
        }
    }
}
