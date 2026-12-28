//! Keys and names are compared where they are read, in every format.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const wire = support.wire;
const decodeWithin = support.decodeWithin;
const RecTree = support.RecTree;
const longName = support.longName;

// ---- keys of open union maps, the format decides strictness -----------------------------------------

fn NestedUnion(comptime depth: usize) type {
    if (depth == 0) return union(enum) { leaf: u8 };
    return union(enum) { next: NestedUnion(depth - 1), leaf: u8 };
}

fn nestedUnionInput(comptime depth: usize, out: *std.ArrayList(u8)) !void {
    // {"next": {"next": ... {"leaf": 1}}} in deterministic CBOR (keys of equal length, one entry each).
    for (0..depth) |_| try out.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'e', 'x', 't' });
    try out.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
}

test "a union's key is not allocated: eight nested unions fit the bound of a schema without any, in both modes" {
    const Root = struct {
        u: NestedUnion(8),
        pub const serde = .{ .deny_unknown_fields = true };
    };
    inline for (.{ .lenient, .strict }) |mode| {
        const cfg: zerde.cbor.ReadConfig = .{ .mode = if (mode == .strict) zerde.cbor.Mode.strict else zerde.cbor.Mode.lenient };
        const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Root, .{}, cfg);
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'u' });
        try nestedUnionInput(8, &input);
        const used = try decodeWithin(zerde.cbor, Root, bound, input.items, cfg);
        try std.testing.expect(used <= bound.output);
    }
    // The bound has no term for the keys, in either format.
    try std.testing.expectEqual(@as(usize, 256), wire.sizes(.{ .whole = zerde.cbor }, Root, .{}, .{}).total());
    try std.testing.expectEqual(@as(usize, 256), wire.sizes(.{ .whole = zerde.json }, Root, .{}, .{}).total());
}

test "figures: a field's own limit against the config's" {
    // The field's max_len and the config's max_string_len: the smaller is the bound (50).
    const Both = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    try std.testing.expectEqual(@as(usize, 50 + 256), wire.sizes(.{ .whole = zerde.json }, Both, .{}, .{ .limits = .{ .max_string_len = 50 } }).total());
}

test "a union that recurses through a list is charged down to max_depth and no further" {
    const Holder3 = struct {
        t: RecTree,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .limits = .{ .max_depth = 11, .max_items = 64 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Holder3, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 't' });
    for (0..4) |_| try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'o', 'd', 'e', 0x81 });
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
    const used = try decodeWithin(zerde.cbor, Holder3, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // Deeper than max_depth is refused by the reader, not by the arena.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, &.{ 0xa1, 0x61, 't' });
    for (0..9) |_| try deep.appendSlice(allocator, &.{ 0xa1, 0x64, 'n', 'o', 'd', 'e', 0x81 });
    try deep.appendSlice(allocator, &.{ 0xa1, 0x64, 'l', 'e', 'a', 'f', 0x01 });
    try std.testing.expectError(error.CborNestingTooDeep, decodeWithin(zerde.cbor, Holder3, bound, deep.items, cfg));
}

// ---- keys are compared where they are read, and never allocated -------------------------------------------------

const Named60 = union(enum) {
    sixty: []const u32,
    other: u8,
    pub const serde = .{ .fields = .{ .sixty = .{ .rename = longName(60, 'a'), .max_len = 300 }, .other = .{ .rename = longName(200, 'b') } } };
};

const Holder60 = struct {
    u: Named60,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "a union key of 60 or 200 characters, escaped or chunked, leaves nothing behind it: 300 elements fit the bound" {
    const cfg = .{ .limits = .{ .max_items = 400, .max_string_len = 256 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Holder60, .{}, cfg);
    // JSON: every character of the key an escape (\u0061), then a payload of 300 numbers.
    var json_input: std.ArrayList(u8) = .empty;
    defer json_input.deinit(allocator);
    try json_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..60) |_| try json_input.appendSlice(allocator, "\\u0061");
    try json_input.appendSlice(allocator, "\":[");
    for (0..300) |index| {
        if (index != 0) try json_input.append(allocator, ',');
        try json_input.append(allocator, '7');
    }
    try json_input.appendSlice(allocator, "]}}");
    const json_used = try decodeWithin(zerde.json, Holder60, bound, json_input.items, cfg);
    try std.testing.expect(json_used <= bound.output);
    // The 200-character name, with a payload of one byte.
    var long_input: std.ArrayList(u8) = .empty;
    defer long_input.deinit(allocator);
    try long_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..200) |_| try long_input.appendSlice(allocator, "\\u0062");
    try long_input.appendSlice(allocator, "\":7}}");
    _ = try decodeWithin(zerde.json, Holder60, bound, long_input.items, cfg);
    // A key longer than every name is no variant, and is not allocated either.
    var too_long: std.ArrayList(u8) = .empty;
    defer too_long.deinit(allocator);
    try too_long.appendSlice(allocator, "{\"u\":{\"");
    for (0..250) |_| try too_long.appendSlice(allocator, "\\u0062");
    try too_long.appendSlice(allocator, "\":7}}");
    try std.testing.expectError(error.InvalidEnumTag, decodeWithin(zerde.json, Holder60, bound, too_long.items, cfg));

    // CBOR: the key in chunks of one byte, and in two chunks, then the payload.
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f });
    for (0..60) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'a' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x99, 0x01, 0x2c });
    for (0..300) |_| try cbor_input.append(allocator, 0x07);
    const cbor_bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Holder60, .{}, cfg);
    const cbor_used = try decodeWithin(zerde.cbor, Holder60, cbor_bound, cbor_input.items, cfg);
    try std.testing.expect(cbor_used <= cbor_bound.output);
    var split: std.ArrayList(u8) = .empty;
    defer split.deinit(allocator);
    try split.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x78, 0x78 });
    for (0..120) |_| try split.append(allocator, 'b');
    try split.appendSlice(allocator, &.{ 0x78, 0x50 });
    for (0..80) |_| try split.append(allocator, 'b');
    try split.appendSlice(allocator, &.{ 0xff, 0x07 });
    _ = try decodeWithin(zerde.cbor, Holder60, cbor_bound, split.items, cfg);
    // Too long for every name; invalid UTF-8 in a chunk is still refused.
    var bad_chunk: std.ArrayList(u8) = .empty;
    defer bad_chunk.deinit(allocator);
    try bad_chunk.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x61, 0xff, 0xff, 0x07 });
    try std.testing.expectError(error.InvalidUtf8, decodeWithin(zerde.cbor, Holder60, cbor_bound, bad_chunk.items, cfg));
    var no_end: std.ArrayList(u8) = .empty;
    defer no_end.deinit(allocator);
    try no_end.appendSlice(allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x61, 'a' });
    try std.testing.expectError(error.UnexpectedEndOfInput, decodeWithin(zerde.cbor, Holder60, cbor_bound, no_end.items, cfg));
}

const WideNames = struct {
    first: []const u32,
    second: []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .first = .{ .rename = longName(80, 'f'), .max_len = 300 }, .second = .{ .rename = longName(70, 's'), .max_len = 20 } } };
};

test "a struct's field names, escaped or chunked, are matched without being allocated, before a 300-element payload" {
    const cfg = .{ .limits = .{ .max_items = 400, .max_string_len = 256 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, WideNames, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"");
    for (0..80) |_| try input.appendSlice(allocator, "\\u0066");
    try input.appendSlice(allocator, "\":[");
    for (0..300) |index| {
        if (index != 0) try input.append(allocator, ',');
        try input.append(allocator, '7');
    }
    try input.appendSlice(allocator, "],\"");
    for (0..70) |_| try input.appendSlice(allocator, "\\u0073");
    try input.appendSlice(allocator, "\":\"x\"}");
    const used = try decodeWithin(zerde.json, WideNames, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // CBOR chunked names, a field after the long list, and an unknown long name refused.
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa2, 0x7f });
    for (0..80) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'f' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x99, 0x01, 0x2c });
    for (0..300) |_| try cbor_input.append(allocator, 0x07);
    try cbor_input.appendSlice(allocator, &.{0x7f});
    for (0..70) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 's' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x61, 'x' });
    const cbor_bound = comptime wire.sizes(.{ .whole = zerde.cbor }, WideNames, .{}, cfg);
    const cbor_used = try decodeWithin(zerde.cbor, WideNames, cbor_bound, cbor_input.items, cfg);
    try std.testing.expect(cbor_used <= cbor_bound.output);
    // The names are the same through the typed read, in any allocator.
    const parsed = try zerde.cbor.parseSlice(WideNames, allocator, cbor_input.items);
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqual(@as(usize, 300), parsed.first.len);
    try std.testing.expectEqualStrings("x", parsed.second);
    var unknown: std.ArrayList(u8) = .empty;
    defer unknown.deinit(allocator);
    try unknown.appendSlice(allocator, &.{ 0xa1, 0x7f });
    for (0..90) |_| try unknown.appendSlice(allocator, &.{ 0x61, 'q' });
    try unknown.appendSlice(allocator, &.{ 0xff, 0x00 });
    try std.testing.expectError(error.UnknownField, zerde.cbor.parseSlice(WideNames, allocator, unknown.items));
}

test "an enum and a bare union variant, escaped or chunked, are matched without allocating" {
    const Color = enum { red, green, blue_green_with_a_long_name };
    const Holder4 = struct {
        c: Color,
        u: union(enum) { plain, with_data: u8 },
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const json = try zerde.json.parseSlice(Holder4, allocator, "{\"c\":\"blue_green_with_a_\\u006cong_name\",\"u\":\"pl\\u0061in\"}");
    try std.testing.expectEqual(Color.blue_green_with_a_long_name, json.c);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(json.u)).plain, std.meta.activeTag(json.u));
    try std.testing.expectError(error.InvalidEnumTag, zerde.json.parseSlice(Holder4, allocator, "{\"c\":\"reddish_but_far_too_long_to_be_any_of_the_names\",\"u\":\"plain\"}"));
    const cbor = try zerde.cbor.parseSlice(Holder4, allocator, &.{ 0xa2, 0x61, 'c', 0x7f, 0x63, 'r', 'e', 'd', 0xff, 0x61, 'u', 0x65, 'p', 'l', 'a', 'i', 'n' });
    try std.testing.expectEqual(Color.red, cbor.c);
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Holder4, allocator, &.{ 0xa2, 0x61, 'c', 0x7f, 0x61, 0xff, 0xff, 0x61, 'u', 0x65, 'p', 'l', 'a', 'i', 'n' }));
}

const Tiny200 = struct {
    u: union(enum) {
        other: u8,
        pub const serde = .{ .fields = .{ .other = .{ .rename = longName(200, 'b') } } };
    },
    wide: u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .wide = .{ .rename = longName(150, 'w') } } };
};

test "a key of 200 characters needs no arena of its own: the bound of a schema with no allocation holds" {
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Tiny200, .{}, .{});
    try std.testing.expectEqual(@as(usize, 256), bound.total());
    var json_input: std.ArrayList(u8) = .empty;
    defer json_input.deinit(allocator);
    try json_input.appendSlice(allocator, "{\"u\":{\"");
    for (0..200) |_| try json_input.appendSlice(allocator, "\\u0062");
    try json_input.appendSlice(allocator, "\":7},\"");
    for (0..150) |_| try json_input.appendSlice(allocator, "\\u0077");
    try json_input.appendSlice(allocator, "\":1}");
    _ = try decodeWithin(zerde.json, Tiny200, bound, json_input.items, .{});
    var cbor_input: std.ArrayList(u8) = .empty;
    defer cbor_input.deinit(allocator);
    try cbor_input.appendSlice(allocator, &.{ 0xa2, 0x61, 'u', 0xa1, 0x7f });
    for (0..200) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'b' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x07, 0x7f });
    for (0..150) |_| try cbor_input.appendSlice(allocator, &.{ 0x61, 'w' });
    try cbor_input.appendSlice(allocator, &.{ 0xff, 0x01 });
    _ = try decodeWithin(zerde.cbor, Tiny200, comptime wire.sizes(.{ .whole = zerde.cbor }, Tiny200, .{}, .{}), cbor_input.items, .{});
}

test "a key read without allocating is as strictly checked as one that is allocated" {
    const Short = union(enum) {
        ab: u8,
        abcd: u8,
    };
    const Holder5 = struct {
        u: Short,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // A key that does not fit the buffer is no name, though its first chunk is one.
    try std.testing.expectError(error.InvalidEnumTag, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x62, 'a', 'b', 0x65, 'c', 'd', 'e', 'f', 'g', 0xff, 0x07 }));
    const exact = try zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x62, 'a', 'b', 0x62, 'c', 'd', 0xff, 0x07 });
    try std.testing.expectEqual(@as(u8, 7), exact.u.abcd);
    // A chunk of another kind, text that is not UTF-8 in a definite key, and a key past max_string_len in escapes.
    try std.testing.expectError(error.InvalidStringChunk, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x7f, 0x41, 'a', 0xff, 0x07 }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Holder5, allocator, &.{ 0xa1, 0x61, 'u', 0xa1, 0x61, 0xff, 0x07 }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Holder5, allocator, "{\"u\":{\"\\u0061\\u0062\\u0063\\u0064\":7}}", .{}, .{ .limits = .{ .max_string_len = 3 } }));
    const ok = try zerde.json.parseSliceWith(Holder5, allocator, "{\"u\":{\"\\u0061\\u0062\\u0063\\u0064\":7}}", .{}, .{ .limits = .{ .max_string_len = 4 } });
    try std.testing.expectEqual(@as(u8, 7), ok.u.abcd);
}

test "a key no field declares is refused as it is read, and allocates nothing" {
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Tiny200, .{}, .{});
    try std.testing.expectEqual(@as(usize, 256), bound.total());
    // Chunked, 1000 bytes: no buffer of its own, and not recorded.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.appendSlice(allocator, &.{ 0xa1, 0x7f });
    for (0..1000) |_| try chunked.appendSlice(allocator, &.{ 0x61, 'z' });
    try chunked.appendSlice(allocator, &.{ 0xff, 0x01 });
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, bound, chunked.items, .{}));
    // Definite and integer keys likewise, and a key past max_string_len keeps its own error.
    // (In an arena of 16 bytes, under the 24 a record of the key would take.)
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, .{ .output = 16, .scratch = 0 }, &.{ 0xa1, 0x63, 'z', 'z', 'z', 0x01 }, .{}));
    try std.testing.expectError(error.UnknownField, decodeWithin(zerde.cbor, Tiny200, .{ .output = 16, .scratch = 0 }, &.{ 0xa1, 0x05, 0x01 }, .{}));
    try std.testing.expectError(error.StringTooLong, decodeWithin(zerde.cbor, Tiny200, bound, chunked.items, .{ .limits = .{ .max_string_len = 100 } }));
    // Where members are not denied the key is checked and recorded as before: a repeated unknown key is refused.
    const Open = struct {
        a: u8,
    };
    try std.testing.expectError(error.DuplicateField, zerde.cbor.parseSlice(Open, allocator, &.{ 0xa3, 0x7f, 0x61, 'z', 0xff, 0x01, 0x7f, 0x61, 'z', 0xff, 0x02, 0x61, 'a', 0x03 }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Open, allocator, &.{ 0xa2, 0x61, 0xff, 0x01, 0x61, 'a', 0x03 }));
}

test "an escaped string ends at max_string_len, and a long key is no name, in JSON" {
    const Short = union(enum) {
        ab: u8,
        abcd: u8,
    };
    const Holder6 = struct {
        u: Short,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The run after the last escape is what takes the key over the limit.
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Holder6, allocator, "{\"u\":{\"\\u0061bcd\":7}}", .{}, .{ .limits = .{ .max_string_len = 3 } }));
    const exact = try zerde.json.parseSliceWith(Holder6, allocator, "{\"u\":{\"\\u0061bcd\":7}}", .{}, .{ .limits = .{ .max_string_len = 4 } });
    try std.testing.expectEqual(@as(u8, 7), exact.u.abcd);
    // The characters that fit are not a name when more follow: "abcd" then "e" is not "abcd".
    try std.testing.expectError(error.InvalidEnumTag, zerde.json.parseSlice(Holder6, allocator, "{\"u\":{\"ab\\u0063\\u0064\\u0065\":7}}"));
    const matched = try zerde.json.parseSlice(Holder6, allocator, "{\"u\":{\"ab\\u0063\\u0064\":7}}");
    try std.testing.expectEqual(@as(u8, 7), matched.u.abcd);
}

// ---- Keys and names of TOML, YAML, ZON, BSON and msgpack: compared where they are read --------------------------

const NameColor = enum { red, green };

const NamedFields = struct { a: u8, c: NameColor };

const NoFields = struct {};

fn allocationsOf(comptime Format: type, comptime T: type, input: []const u8) !usize {
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const value = try zerde.parseSliceAliased(Format, T, counting.allocator(), input);
    _ = value;
    return counting.allocations;
}

/// A read of declared keys and of an enum's name allocates what a read that ignores every member does: the
/// document the format builds first, and nothing for the keys and names themselves.
fn expectNamesFree(comptime Format: type, input: []const u8) !void {
    try std.testing.expectEqual(try allocationsOf(Format, NoFields, input), try allocationsOf(Format, NamedFields, input));
}

test "TOML and YAML read a declared key and an enum name without allocating" {
    try expectNamesFree(zerde.toml, "a = 1\nc = \"red\"\n");
    try expectNamesFree(zerde.toml, "a = 1\nc = \"r\\u0065d\"\n");
    try expectNamesFree(zerde.yaml, "a: 1\nc: red\n");
    try expectNamesFree(zerde.yaml, "a: 1\nc: \"red\"\n");
    const toml = try zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"gre\\u0065n\"\n");
    try std.testing.expectEqual(NameColor.green, toml.c);
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"blue\"\n"));
    // Longer than every name, and one of them up to there.
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.toml, NamedFields, allocator, "a = 1\nc = \"greener\"\n"));
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.yaml, NamedFields, allocator, "a: 1\nc: greener\n"));
}

test "ZON reads an enum's name from a string literal without allocating" {
    // A literal in escapes, an enum literal and a plain literal: the same allocations as a read of no member.
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = \"r\\x65d\" }");
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = \"red\" }");
    try expectNamesFree(zerde.zon, ".{ .a = 1, .c = .red }");
    const green = try zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"gre\\x65n\" }");
    try std.testing.expectEqual(NameColor.green, green.c);
    // A name is the exact length of the longest one, or it is none; a longer literal is read to its end.
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"gre\\x65en\" }"));
    try std.testing.expectError(error.InvalidEnumTag, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"reddddddddddddddddddddd\" }"));
    try std.testing.expectError(error.InvalidStringLiteral, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"reddddddddddddddddddddd\\q\" }"));
    try std.testing.expectError(error.InvalidStringLiteral, zerde.parseSliceAliased(zerde.zon, NamedFields, allocator, ".{ .a = 1, .c = \"r\\q\" }"));
}

test "BSON and msgpack read a declared key and an enum name without allocating" {
    const bson = [_]u8{ 23, 0, 0, 0, 0x10, 'a', 0, 1, 0, 0, 0, 0x02, 'c', 0, 4, 0, 0, 0, 'r', 'e', 'd', 0, 0 };
    try std.testing.expectEqual(@as(usize, 0), try allocationsOf(zerde.bson, NamedFields, &bson));
    const msgpack = [_]u8{ 0x82, 0xa1, 'a', 0x01, 0xa1, 'c', 0xa3, 'r', 'e', 'd' };
    try std.testing.expectEqual(@as(usize, 0), try allocationsOf(zerde.msgpack, NamedFields, &msgpack));
    const got = try zerde.parseSliceAliased(zerde.msgpack, NamedFields, allocator, &msgpack);
    try std.testing.expectEqual(NameColor.red, got.c);
}

/// Reads `{a: 1, c: "red"}` member by member and hands every key and string read the failing allocator, so a read
/// that allocates for a key or a name, even to free it again, is `error.OutOfMemory` here whatever the document built.
fn expectKeyReadsFree(deserializer: anytype) !void {
    const none = std.testing.failing_allocator;
    try deserializer.beginObject();
    const first = (try deserializer.nextObjectField(none)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a", first.bytes);
    try std.testing.expect(!first.allocated);
    _ = try deserializer.readNumber();
    const second = (try deserializer.nextObjectField(none)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("c", second.bytes);
    try std.testing.expect(!second.allocated);
    const name = try deserializer.readString(none);
    try std.testing.expectEqualStrings("red", name.bytes);
    try std.testing.expect(!name.allocated);
    try std.testing.expectEqual(@as(?zerde.typed.StringToken, null), try deserializer.nextObjectField(none));
}

test "a key and a string are read by every format with no allocation, whatever the allocator" {
    var toml = try zerde.toml.sliceDeserializer(allocator, "a = 1\nc = \"red\"\n", .{});
    defer toml.deinit(allocator);
    try expectKeyReadsFree(&toml);
    var yaml = try zerde.yaml.sliceDeserializer(allocator, "a: 1\nc: red\n", .{});
    defer yaml.deinit(allocator);
    try expectKeyReadsFree(&yaml);
    var zon = try zerde.zon.sliceDeserializer(allocator, ".{ .a = 1, .c = .red }", .{});
    defer zon.deinit(allocator);
    try expectKeyReadsFree(&zon);
    var msgpack = try zerde.msgpack.sliceDeserializer(allocator, &.{ 0x82, 0xa1, 'a', 0x01, 0xa1, 'c', 0xa3, 'r', 'e', 'd' }, .{});
    defer msgpack.deinit(allocator);
    try expectKeyReadsFree(&msgpack);
    var bson = try zerde.bson.sliceDeserializer(allocator, &.{ 23, 0, 0, 0, 0x10, 'a', 0, 1, 0, 0, 0, 0x02, 'c', 0, 4, 0, 0, 0, 'r', 'e', 'd', 0, 0 }, .{});
    defer bson.deinit(allocator);
    try expectKeyReadsFree(&bson);
}
