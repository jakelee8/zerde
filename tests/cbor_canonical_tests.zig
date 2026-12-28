//! `canonicalize` and `canonicalizeInto`, and negative zero.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const writeInWindows = support.writeInWindows;
const expectWindows = support.expectWindows;
const readInChunks = support.readInChunks;
const expectCborError = support.expectCborError;
const Probe = support.Probe;
const Shape = support.Shape;
const Real = support.Real;
const nestedCbor = support.nestedCbor;
const Op = support.Op;
const expectStrict = support.expectStrict;
const WithExtras = support.WithExtras;
const expectRefusedInChunks = support.expectRefusedInChunks;

// ---- canonicalizeInto, the deterministic form into caller buffers ------------------------------------------------

/// `canonicalizeInto` with buffers of exactly the sizes it documents, and `canonicalize` to compare with.
fn expectCanonicalInto(input: []const u8) !void {
    const expected = try zerde.cbor.canonicalize(allocator, input);
    defer allocator.free(expected);
    var dst: [4096]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(64)]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(dst[0..input.len], &scratch, input);
    try std.testing.expectEqualSlices(u8, expected, got);
    // And it is what a strict read takes, which is its point.
    var again = try zerde.cbor.pullReader(allocator, got, strict);
    defer again.deinit();
    while (try again.next()) |_| {}
    try again.finish();
}

fn canonicalError(expected: anyerror, input: []const u8) !void {
    var dst: [4096]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(64)]u8 = undefined;
    try std.testing.expectError(expected, zerde.cbor.canonicalizeInto(dst[0..@min(input.len, dst.len)], &scratch, input));
}

test "canonicalizeInto gives what canonicalize gives, for items in every spelling" {
    // Scalars: non-minimal heads, floats in every width, simple values.
    try expectCanonicalInto(&.{ 0x18, 0x05 });
    try expectCanonicalInto(&.{ 0x19, 0x00, 0x20 });
    try expectCanonicalInto(&.{ 0x3b, 0, 0, 0, 0, 0, 0, 0, 0x04 });
    try expectCanonicalInto(&.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 });
    try expectCanonicalInto(&.{ 0xfa, 0x7f, 0xc0, 0, 0 });
    try expectCanonicalInto(&.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 });
    try expectCanonicalInto(&.{0xf6});
    // A simple value in two bytes stays; the pull reader has no event for it, so only the form is compared.
    var simple: [4]u8 = undefined;
    var none: [8]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0xff }, try zerde.cbor.canonicalizeInto(&simple, &none, &.{ 0xf8, 0xff }));
    // Strings in chunks, and the empty ones.
    try expectCanonicalInto(&.{ 0x7f, 0x61, 'a', 0x60, 0x62, 'b', 'c', 0xff });
    try expectCanonicalInto(&.{ 0x5f, 0x41, 1, 0x40, 0x42, 2, 3, 0xff });
    try expectCanonicalInto(&.{ 0x7f, 0xff });
    // An indefinite array and map nested in a definite one, keys in a scrambled order and in mixed spellings.
    try expectCanonicalInto(&.{ 0x9f, 0xbf, 0x62, 'b', 'b', 0x01, 0x61, 'z', 0x02, 0x18, 0x07, 0x03, 0x01, 0x04, 0x7f, 0x61, 'k', 0xff, 0x05, 0xff, 0xa1, 0x41, 0x61, 0x80, 0xff });
    try expectCanonicalInto(&.{ 0xa3, 0x61, 'b', 0x01, 0x20, 0x02, 0x0a, 0x03 });
    try expectCanonicalInto(&.{ 0xa4, 0xf5, 0x00, 0xf4, 0x01, 0xf6, 0x02, 0xf9, 0x3c, 0x00, 0x03 });
    // Keys that differ only in a long common prefix, and one that is a prefix of another.
    try expectCanonicalInto(&.{ 0xa3, 0x63, 'a', 'b', 'd', 0x00, 0x63, 'a', 'b', 'c', 0x01, 0x62, 'a', 'b', 0x02 });
    // The same key spelled chunked and plain is one key; chunked keys in two spellings of different strings are two.
    try expectCanonicalInto(&.{ 0xa2, 0x7f, 0x61, 'a', 0x61, 'c', 0xff, 0x00, 0x7f, 0x62, 'a', 'b', 0xff, 0x01 });
    // A float key beside an integer key, and 0.0 and 1.0 in different widths.
    try expectCanonicalInto(&.{ 0xa3, 0xfa, 0x3f, 0x80, 0, 0, 0x00, 0xf9, 0x00, 0x00, 0x01, 0x01, 0x02 });
    // Real items: the corpus files, written with indefinite maps in declaration order, come out in the deterministic form.
    inline for (.{ "object_nested.cbor", "object_array.cbor", "object_integer_keys.cbor", "mixed_scalars.cbor", "union_struct_payload.cbor", "object_optional_patch_value.cbor", "float.cbor" }) |name| {
        try expectCanonicalInto(@embedFile("corpus/cbor/" ++ name));
    }
}

test "canonicalizeInto moves the items of an indefinite array up when their count needs a longer head" {
    // 30 items: a head of two bytes; 300: three. Nested, so the inner shift happens inside the outer one.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.append(allocator, 0x9f);
    for (0..30) |index| try input.append(allocator, @intCast(index % 20));
    try input.append(allocator, 0x9f);
    for (0..300) |_| try input.append(allocator, 0x01);
    try input.appendSlice(allocator, &.{ 0xff, 0xff });
    const expected = try zerde.cbor.canonicalize(allocator, input.items);
    defer allocator.free(expected);
    var dst: [1024]u8 = undefined;
    var scratch: [8]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(&dst, &scratch, input.items);
    try std.testing.expectEqualSlices(u8, expected, got);
    try std.testing.expectEqual(@as(u8, 0x98), got[0]);
    try std.testing.expectEqual(@as(u8, 31), got[1]);
    // The head of the inner array is three bytes (0x99 and 300).
    try std.testing.expectEqualSlices(u8, &.{ 0x99, 0x01, 0x2c }, got[2 + 30 ..][0..3]);
    // Not enough room for the move is an error and not an overrun.
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0 .. expected.len - 1], &scratch, input.items));
}

test "canonicalizeInto refuses what canonicalize refuses, and a map key that is an array or a map" {
    // A count that the input cannot hold is the fault of the input, whatever room the output and the scratch have.
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.cbor.canonicalizeInto(&.{}, &.{}, &.{ 0x9a, 0xff, 0xff, 0xff, 0xff }));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.cbor.canonicalizeInto(&.{}, &.{}, &.{ 0xba, 0xff, 0xff, 0xff, 0xff, 0x01, 0x01 }));
    try canonicalError(error.UnexpectedTag, &.{ 0xc1, 0x01 });
    try canonicalError(error.UnexpectedTag, &.{ 0xd9, 0xd9, 0xf7, 0x00 });
    try std.testing.expectError(error.UnexpectedTag, zerde.cbor.canonicalize(allocator, &.{ 0xd9, 0xd9, 0xf7, 0x00 }));
    try canonicalError(error.UnexpectedTag, &.{ 0xa1, 0x01, 0xc1, 0x01 });
    try canonicalError(error.InvalidUtf8, &.{ 0x62, 0xc3, 0x28 });
    try canonicalError(error.InvalidUtf8, &.{ 0xa1, 0x62, 0xc3, 0x28, 0x00 });
    try canonicalError(error.InvalidUtf8, &.{ 0x7f, 0x61, 'a', 0x61, 0xff, 0xff });
    try canonicalError(error.InvalidStringChunk, &.{ 0x7f, 0x41, 'a', 0xff });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0x82, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0xa1, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0x9f, 0x01 });
    try canonicalError(error.UnexpectedEndOfInput, &.{ 0xb9, 0xff, 0xff });
    try canonicalError(error.TrailingCharacters, &.{ 0x01, 0x02 });
    try canonicalError(error.InvalidSimpleValue, &.{ 0xf8, 0x10 });
    try canonicalError(error.InvalidAdditionalInfo, &.{0x1c});
    // A key that is an array or a map, or a tag.
    try canonicalError(error.UnexpectedType, &.{ 0xa1, 0x81, 0x01, 0x00 });
    try canonicalError(error.UnexpectedType, &.{ 0xa1, 0xa0, 0x00 });
    try canonicalError(error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x01, 0x00 });
    // Nesting: 128 containers is the most, a 129th is refused.
    var deep: [300]u8 = undefined;
    @memset(deep[0..128], 0x81);
    deep[128] = 0x01;
    var dst: [300]u8 = undefined;
    var scratch: [8]u8 = undefined;
    _ = try zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..129]);
    @memset(deep[0..129], 0x81);
    deep[129] = 0x01;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..130]));
    // A map as the 129th container, under arrays: only the map's own check can refuse it.
    @memset(deep[0..128], 0x81);
    deep[128] = 0xa0;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, deep[0..129]));
    var maps: [300]u8 = undefined;
    for (0..129) |level| {
        maps[level * 2] = 0xa1;
        maps[level * 2 + 1] = 0x00;
    }
    maps[258] = 0x00;
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.canonicalizeInto(&dst, &scratch, maps[0..259]));
}

test "canonicalizeInto finds a repeated key in any spelling, and 0.0 with -0.0, wherever they sort" {
    const E = error.DuplicateField;
    try canonicalError(E, &.{ 0xa2, 0x01, 0x00, 0x18, 0x01, 0x01 }); // 1 and 1 spelled in two ways
    try canonicalError(E, &.{ 0xa2, 0x61, 'a', 0x00, 0x7f, 0x61, 'a', 0xff, 0x01 }); // "a" and a chunked "a"
    try canonicalError(E, &.{ 0xa2, 0x42, 1, 2, 0x00, 0x5f, 0x41, 1, 0x41, 2, 0xff, 0x01 }); // h'0102' twice
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x3c, 0x00, 0x00, 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0, 0x01 }); // 1.0 in two widths
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x80, 0x00, 0x00 }); // 0.0 and -0.0
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x00, 0x00, 0x00, 0xfb, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x00 });
    try canonicalError(E, &.{ 0xa3, 0xf9, 0x00, 0x00, 0x00, 0xf9, 0x00, 0x01, 0x00, 0xf9, 0x80, 0x00, 0x00 }); // with a key between
    try canonicalError(E, &.{ 0xa2, 0xf9, 0x7e, 0x00, 0x00, 0xfa, 0x7f, 0xc0, 0x00, 0x00, 0x01 }); // NaN twice
    try canonicalError(E, &.{ 0xa1, 0x61, 'x', 0xa2, 0x01, 0x00, 0x01, 0x01 }); // in a value
    try canonicalError(E, &.{ 0x81, 0xbf, 0x00, 0x00, 0x00, 0x01, 0xff }); // in an indefinite map in an array
    // Different keys are fine: 0.0 alone, -0.0 alone, 1 and 1.0.
    try expectCanonicalInto(&.{ 0xa1, 0xf9, 0x80, 0x00, 0x00 });
    try expectCanonicalInto(&.{ 0xa2, 0x01, 0x00, 0xf9, 0x3c, 0x00, 0x01 });
    // And the same key in different maps.
    try expectCanonicalInto(&.{ 0x82, 0xa1, 0x01, 0x00, 0xa1, 0x01, 0x01 });
}

test "canonicalizeInto refuses an input its 32-bit offsets cannot name, before it reads any of it" {
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const byte: u8 = 1;
    // A slice of 4 GiB and a byte, over memory that is never touched.
    const huge = @as([*]const u8, @ptrCast(&byte))[0 .. @as(usize, std.math.maxInt(u32)) + 1];
    var dst: [1]u8 = undefined;
    var scratch: [8]u8 = undefined;
    try std.testing.expectError(error.InputTooLarge, zerde.cbor.canonicalizeInto(&dst, &scratch, huge));
}

test "canonicalizeInto allocates nothing, and says when its scratch or its output is too small" {
    // Nested maps hold their entries at once: 3 + 2 + 1.
    const input = [_]u8{ 0xa3, 0x03, 0xa2, 0x02, 0xa1, 0x01, 0x00, 0x00, 0x01, 0x01, 0x00, 0x02, 0x00 };
    var dst: [64]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(6)]u8 = undefined;
    const got = try zerde.cbor.canonicalizeInto(&dst, &scratch, &input);
    const expected = try zerde.cbor.canonicalize(allocator, &input);
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, got);
    // The entries of a map and of the maps that hold it are counted together: five entries are not enough, six are.
    var small: [zerde.cbor.canonicalScratchSize(5)]u8 = undefined;
    try std.testing.expectError(error.OutOfMemory, zerde.cbor.canonicalizeInto(&dst, &small, &input));
    // A scratch that is not aligned still works, with the bytes the size function adds.
    var offset: [zerde.cbor.canonicalScratchSize(6) + 1]u8 align(8) = undefined;
    _ = try zerde.cbor.canonicalizeInto(&dst, offset[1..], &input);
    // The output is at most the input, so a buffer of the input's length is enough, and one byte short is not for a
    // map that is already deterministic.
    _ = try zerde.cbor.canonicalizeInto(dst[0..input.len], &scratch, &input);
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0 .. input.len - 1], &scratch, &input));
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(dst[0..0], &scratch, &.{0x01}));
    // Strings are copied once and checked: a long chunked one that is exactly the buffer.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.append(allocator, 0x7f);
    for (0..40) |_| try chunked.appendSlice(allocator, &.{ 0x65, 'h', 'e', 'l', 'l', 'o' });
    try chunked.append(allocator, 0xff);
    var big: [256]u8 = undefined;
    const joined = try zerde.cbor.canonicalizeInto(big[0..202], &scratch, chunked.items);
    try std.testing.expectEqual(@as(usize, 202), joined.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 200 }, joined[0..2]);
    try std.testing.expectError(error.NoSpaceLeft, zerde.cbor.canonicalizeInto(big[0..201], &scratch, chunked.items));
}

test "limits: depth, items and string length" {
    // Depth: a map holding an array holding an array is three levels.
    const three = [_]u8{ 0xa1, 0x61, 'x', 0x81, 0x81, 0x00 };
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &three, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 3 } });
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Probe, allocator, &three, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 2 } }));
    // Typed containers count the same way.
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith([]const []const u16, allocator, &.{ 0x81, 0x80 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 1 } }));
    // The most the fixed stack holds is allowed: 127 arrays in a map is 128 containers, 128 is not.
    const fits = try nestedCbor(127, 0x81);
    defer allocator.free(fits);
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, fits, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 128 } });
    const over = try nestedCbor(128, 0x81);
    defer allocator.free(over);
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Probe, allocator, over, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 128 } }));

    // Items: the map, its key and its value are three.
    const two_pairs = [_]u8{ 0xa2, 0x61, 'x', 0x00, 0x61, 'y', 0x00 };
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &two_pairs, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 5 } });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &two_pairs, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 4 } }));
    // A skipped array's elements count, and a typed array's.
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x83, 0x01, 0x02, 0x03 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 5 } }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith([]const u16, allocator, &.{ 0x83, 0x01, 0x02, 0x03 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 3 } }));
    const sixteen = try zerde.cbor.parseSliceWith([]const u16, allocator, &.{ 0x83, 0x01, 0x02, 0x03 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 4 } });
    allocator.free(sixteen);

    // String length: text and bytes, definite and in chunks, and a skipped string.
    const Text = struct { s: []const u8 };
    const hi = [_]u8{ 0xa1, 0x61, 's', 0x62, 'h', 'i' };
    const text = try zerde.cbor.parseSliceWith(Text, allocator, &hi, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } });
    allocator.free(text.s);
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Text, allocator, &hi, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 1 } }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(zerde.ByteString, allocator, &.{ 0x43, 1, 2, 3 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith([]const u8, allocator, &.{ 0x7f, 0x62, 'h', 'i', 0x62, 'h', 'i', 0xff }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 3 } }));
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x43, 1, 2, 3 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    // A key is a string too.
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x63, 'a', 'b', 'c', 0x00 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
}

test "JSON limits: depth, items and string length" {
    const Text = struct { s: []const u8 };
    // Depth: the object and two arrays.
    const three = "{\"x\":[[0]]}";
    _ = try zerde.json.parseSliceWith(Probe, allocator, three, .{}, zerde.json.ReadConfig{ .limits = .{ .max_depth = 3 } });
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(Probe, allocator, three, .{}, zerde.json.ReadConfig{ .limits = .{ .max_depth = 2 } }));
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith([]const []const u16, allocator, "[[]]", .{}, zerde.json.ReadConfig{ .limits = .{ .max_depth = 1 } }));

    // Items: the object, two keys and two values are five.
    const pairs = "{\"x\":0,\"y\":0}";
    _ = try zerde.json.parseSliceWith(Probe, allocator, pairs, .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 5 } });
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, pairs, .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 4 } }));
    // A skipped number, string and literal each count.
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, "{\"x\":[1,\"a\",null,true,false]}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 6 } }));
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith([]const u16, allocator, "[1,2,3]", .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 3 } }));
    const three_items = try zerde.json.parseSliceWith([]const u16, allocator, "[1,2,3]", .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 4 } });
    allocator.free(three_items);

    // String length counts decoded bytes: "\u00e9" is two bytes, and an escape is one.
    const fits = try zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"h\\u00e9\"}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 3 } });
    allocator.free(fits.s);
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"h\\u00e9\"}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"abc\"}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Probe, allocator, "{\"x\":\"abc\"}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Probe, allocator, "{\"abc\":1}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
}

test "strict checks the order of the keys of a union, and the items limit counts keys exactly" {
    try expectStrict(Op, error.NonDeterministicEncoding, &.{ 0xa2, 0x02, 0x07, 0x01, 0x00 });
    try expectStrict(Shape, error.NonDeterministicEncoding, &.{ 0xa2, 0x66, 'c', 'i', 'r', 'c', 'l', 'e', 0x01, 0x65, 'l', 'a', 'b', 'e', 'l', 0x61, 'x' });
    // Not strict, the second entry is a length mismatch whatever its order.
    try expectCborError(Op, error.LengthMismatch, &.{ 0xa2, 0x02, 0x07, 0x01, 0x00 });
    // A double that is infinity or NaN is not preferred; a half is.
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x7f, 0xf0, 0, 0, 0, 0, 0, 0 });
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x7f, 0xf8, 0, 0, 0, 0, 0, 0 });
    // An array key is one item and its elements: a map, [1], 0 is four items, however it is reached.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0x01, 0x00 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 4 } });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0x01, 0x00 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 3 } }));
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81, 0x01, 0x00 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 6 } });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81, 0x01, 0x00 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 5 } }));
    // Every JSON value kind counts once: an object, a key, an array and one element is four.
    inline for (.{ "1", "\"a\"", "null", "true", "false", "[]", "{}" }) |element| {
        const text = "{\"x\":[" ++ element ++ "]}";
        _ = try zerde.json.parseSliceWith(Probe, allocator, text, .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 4 } });
        try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(Probe, allocator, text, .{}, zerde.json.ReadConfig{ .limits = .{ .max_items = 3 } }));
    }
}

test "strict checks the order of text keys in a union that also has integer keys" {
    const Wide = union(enum) {
        a: u8,
        c: u8,
        n: u8,
        pub const serde = .{ .fields = .{ .n = .{ .key = 5 } } };
    };
    try expectStrict(Wide, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'c', 0x01, 0x61, 'a', 0x01 });
    try expectStrict(Wide, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'a', 0x01, 0x05, 0x01 });
    _ = try zerde.cbor.parseSliceWith(Wide, allocator, &.{ 0xa1, 0x61, 'c', 0x01 }, .{}, strict);
}

// ---- negative zero: `refuse_negative_zero` on a read, `normalize_negative_zero` on a write ----------------------------------

const negative_zero_heads = [_][]const u8{
    &.{ 0xf9, 0x80, 0x00 },
    &.{ 0xfa, 0x80, 0x00, 0x00, 0x00 },
    &.{ 0xfb, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
};

/// `{"v": <head>}`, the item a body of one float is.
fn floatBody(head: []const u8) !std.ArrayList(u8) {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    try body.appendSlice(allocator, &.{ 0xa1, 0x61, 'v' });
    try body.appendSlice(allocator, head);
    return body;
}

test "refuse_negative_zero refuses -0.0 in every width, wherever it is, and the default reads it" {
    const refuse: zerde.cbor.ReadConfig = .{ .refuse_negative_zero = true };
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, refuse));
        const read = try zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, .{});
        try std.testing.expect(read.v == 0 and std.math.signbit(read.v));
    }
    // In the strict mode of a deterministic read, where the half float is the one form of it.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, zerde.cbor.ReadConfig{ .mode = .strict, .refuse_negative_zero = true }));
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, zerde.cbor.ReadConfig{ .mode = .strict });
    // In a skipped value, in a skipped key, inside a skipped array, and in a `Raw` item.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x81, 0xf9, 0x80, 0x00 }, .{}, refuse));
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xf9, 0x80, 0x00, 0x01 }, .{}, refuse));
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0xf9, 0x80, 0x00, 0x01 }, .{}, refuse));
    const Boxed = struct { raw: zerde.cbor.Raw };
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Boxed, allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0x01, 0xf9, 0x80, 0x00 }, .{}, refuse));
    // The pull reader reads the same way.
    var pull = try zerde.cbor.pullReader(allocator, &.{ 0xf9, 0x80, 0x00 }, refuse);
    defer pull.deinit();
    try std.testing.expectError(error.NegativeZero, pull.next());
    // What is not -0.0 is read: +0 in every width, the smallest negative half, a negative single that is not zero, and -1.
    const fine = [_][]const u8{
        &.{ 0xf9, 0x00, 0x00 },
        &.{ 0xfa, 0x00, 0x00, 0x00, 0x00 },
        &.{ 0xfb, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        &.{ 0xf9, 0x80, 0x01 },
        &.{ 0xfa, 0x80, 0x00, 0x00, 0x01 },
        &.{ 0xfb, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 },
        &.{ 0xf9, 0xbc, 0x00 },
    };
    for (fine) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        _ = try zerde.cbor.parseSliceWith(Real, allocator, body.items, .{}, refuse);
    }
}

test "a resumable read honours refuse_negative_zero in a field and inside a Raw, as the whole read does" {
    const Holder = struct {
        t: []const u8,
        raw: zerde.cbor.Raw,
        f: f64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    // Keys in encoded order: "f", "t", "raw".
    const field = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x80, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x01 };
    const inside_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x81, 0xf9, 0x80, 0x00 };
    const refuse: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    for ([_][]const u8{ &field, &inside_raw }) |input| {
        try expectRefusedInChunks(Holder, .{}, refuse, error.NegativeZero, input);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const whole = try zerde.cbor.parseSliceWith(Holder, arena_state.allocator(), input, .{}, strict);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, strict, arena_state.allocator(), input, &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
}

const ZeroFloats = struct { h: f16, s: f32, d: f64 };

test "normalize_negative_zero writes -0.0 as +0 in every width, and leaves every other float and the default alone" {
    const normalize = .{ .normalize_negative_zero = true, .deterministic = true };
    var out = try writeCbor(Real{ .v = -0.0 }, .{}, normalize);
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 }, out.written());
    var plain = try writeCbor(Real{ .v = -0.0 }, .{}, .{ .deterministic = true });
    defer plain.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, plain.written());
    // Without `deterministic` a float keeps its width (here a double), and still has no sign.
    var wide = try writeCbor(Real{ .v = -0.0 }, .{}, .{ .normalize_negative_zero = true });
    defer wide.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 'v', 0xfb, 0, 0, 0, 0, 0, 0, 0, 0, 0xff }, wide.written());
    // Half, single and double fields, deterministic or not: what is written reads back with the refusal on.
    inline for (.{ .{ .normalize_negative_zero = true }, normalize }) |cfg| {
        var zeros = try writeCbor(ZeroFloats{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg);
        defer zeros.deinit();
        const back = try zerde.cbor.parseSliceWith(ZeroFloats, allocator, zeros.written(), .{}, .{ .refuse_negative_zero = true });
        try std.testing.expect(!std.math.signbit(back.h) and !std.math.signbit(back.s) and !std.math.signbit(back.d));
    }
    // Other floats are written as they were: a negative number, the smallest negative half, a NaN and an infinity.
    for ([_]f64{ -1.5, -5.960464477539063e-8, std.math.nan(f64), -std.math.inf(f64), 0.0 }) |value| {
        var same = try writeCbor(Real{ .v = value }, .{}, normalize);
        defer same.deinit();
        var base = try writeCbor(Real{ .v = value }, .{}, .{ .deterministic = true });
        defer base.deinit();
        try std.testing.expectEqualSlices(u8, base.written(), same.written());
    }
}

test "normalize_negative_zero refuses a Raw or extras item that holds -0.0, which a write copies as it is" {
    const Boxed = struct { raw: zerde.cbor.Raw };
    const holds = Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x80, 0x00 } } };
    inline for ([_]bool{ false, true }) |deterministic| {
        var plain = try writeCbor(holds, .{}, .{ .deterministic = deterministic });
        plain.deinit();
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, holds, .{}, .{ .deterministic = deterministic, .normalize_negative_zero = true }));
    }
    // A Raw without one is written.
    var fine = try writeCbor(Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x00, 0x00 } } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true });
    fine.deinit();
    // The same for the extras of a struct.
    const input = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'x', 0xf9, 0x80, 0x00 };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    var kept = try writeCbor(decoded, .{}, .{ .deterministic = true });
    kept.deinit();
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, decoded, .{}, .{ .deterministic = true, .normalize_negative_zero = true }));
}

test "the value writer and the encoder of a hook normalize -0.0 on request, and a Raw is rewritten or refused" {
    inline for ([_]bool{ false, true }) |deterministic| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var writer = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic, .normalize_negative_zero = true });
        defer writer.deinit();
        try writer.beginArray();
        try writer.writeFloat(-0.0);
        try writer.writeFloat(-2.0);
        try writer.endArray();
        try writer.finish();
        const zero_bytes: []const u8 = if (deterministic) &.{ 0xf9, 0x00, 0x00 } else &.{ 0xfb, 0, 0, 0, 0, 0, 0, 0, 0 };
        const two_bytes: []const u8 = if (deterministic) &.{ 0xf9, 0xc0, 0x00 } else &.{ 0xfb, 0xc0, 0, 0, 0, 0, 0, 0, 0 };
        try std.testing.expectEqualSlices(u8, zero_bytes, out.written()[1..][0..zero_bytes.len]);
        try std.testing.expectEqualSlices(u8, two_bytes, out.written()[1 + zero_bytes.len ..]);
        // The default keeps the sign.
        out.clearRetainingCapacity();
        var keeping = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic });
        defer keeping.deinit();
        try keeping.writeFloat(-0.0);
        try std.testing.expect(out.written()[0] == (if (deterministic) @as(u8, 0xf9) else 0xfb));
        try std.testing.expect(out.written()[1] == 0x80);
        // A Raw: a deterministic write puts it in canonical form, without the sign; another refuses it.
        out.clearRetainingCapacity();
        var raw = zerde.cbor.valueWriter(allocator, &out.writer, .{ .deterministic = deterministic, .normalize_negative_zero = true });
        defer raw.deinit();
        const item = [_]u8{ 0x82, 0x01, 0xfa, 0x80, 0x00, 0x00, 0x00 };
        if (deterministic) {
            try raw.writeRaw(&item);
            try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x01, 0xf9, 0x00, 0x00 }, out.written());
        } else {
            try std.testing.expectError(error.NegativeZero, raw.writeRaw(&item));
        }
    }
    // The encoder of a hook.
    var buffer: [16]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&buffer);
    var encoder: zerde.cbor.Encoder = .{ .writer = &fixed, .deterministic = true, .normalize_zero = true };
    try encoder.writeFloat(-0.0);
    try std.testing.expectEqualSlices(u8, &.{ 0xf9, 0x00, 0x00 }, fixed.buffered());
    try std.testing.expectError(error.NegativeZero, encoder.writeRaw(&.{ 0xf9, 0x80, 0x00 }));
    var kept = std.Io.Writer.fixed(&buffer);
    var keeping: zerde.cbor.Encoder = .{ .writer = &kept, .deterministic = true };
    try keeping.writeFloat(-0.0);
    try std.testing.expectEqualSlices(u8, &.{ 0xf9, 0x80, 0x00 }, kept.buffered());
}

test "canonicalizeWith and canonicalizeIntoWith write -0.0 as +0, keys in the order they are written, and the default keeps it" {
    // A map of 0.5 and -0.0 as keys: -0.0 sorts after 0.5 as 0xf98000 and before it as 0xf90000.
    const input = [_]u8{ 0xa2, 0xf9, 0x38, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02, 0x00 };
    const kept = [_]u8{ 0xa2, 0xf9, 0x38, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02 };
    const normalized = [_]u8{ 0xa2, 0xf9, 0x00, 0x00, 0x02, 0xf9, 0x38, 0x00, 0x01 };
    const item = input[0 .. input.len - 1];
    const heap_kept = try zerde.cbor.canonicalize(allocator, item);
    defer allocator.free(heap_kept);
    try std.testing.expectEqualSlices(u8, &kept, heap_kept);
    const heap_normalized = try zerde.cbor.canonicalizeWith(allocator, item, .{ .normalize_negative_zero = true });
    defer allocator.free(heap_normalized);
    try std.testing.expectEqualSlices(u8, &normalized, heap_normalized);
    var dst: [32]u8 = undefined;
    var scratch: [zerde.cbor.canonicalScratchSize(8)]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &kept, try zerde.cbor.canonicalizeInto(&dst, &scratch, item));
    try std.testing.expectEqualSlices(u8, &normalized, try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, item, .{ .normalize_negative_zero = true }));
    // 0.0 and -0.0 as keys of one map are still one key twice.
    const both = [_]u8{ 0xa2, 0xf9, 0x00, 0x00, 0x01, 0xf9, 0x80, 0x00, 0x02 };
    try std.testing.expectError(error.DuplicateField, zerde.cbor.canonicalizeWith(allocator, &both, .{ .normalize_negative_zero = true }));
    try std.testing.expectError(error.DuplicateField, zerde.cbor.canonicalizeIntoWith(&dst, &scratch, &both, .{ .normalize_negative_zero = true }));
    // Every width of -0.0, as a value, is the half +0.
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        const want = [_]u8{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 };
        try std.testing.expectEqualSlices(u8, &want, try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, body.items, .{ .normalize_negative_zero = true }));
        const heap = try zerde.cbor.canonicalizeWith(allocator, body.items, .{ .normalize_negative_zero = true });
        defer allocator.free(heap);
        try std.testing.expectEqualSlices(u8, &want, heap);
    }
}

test "a public body with -0 is stored as +0: a lenient read that does not refuse, then a write that normalizes, from JSON or CBOR alike" {
    const store = .{ .deterministic = true, .normalize_negative_zero = true };
    const refuse_strict: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    // The JSON body and the CBOR bodies (each width of -0.0) are the same value, with its sign, to the lenient read.
    const from_json = try zerde.json.parseSlice(Real, allocator, "{\"v\":-0}");
    try std.testing.expect(from_json.v == 0 and std.math.signbit(from_json.v));
    var from_json_bytes = try writeCbor(from_json, .{}, store);
    defer from_json_bytes.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'v', 0xf9, 0x00, 0x00 }, from_json_bytes.written());
    for (negative_zero_heads) |head| {
        var body = try floatBody(head);
        defer body.deinit(allocator);
        const lenient = try zerde.cbor.parseSlice(Real, allocator, body.items);
        try std.testing.expect(std.math.signbit(lenient.v));
        var stored = try writeCbor(lenient, .{}, store);
        defer stored.deinit();
        try std.testing.expectEqualSlices(u8, from_json_bytes.written(), stored.written());
        // The same bytes by rewriting the body itself.
        var dst: [16]u8 = undefined;
        var scratch: [zerde.cbor.canonicalScratchSize(4)]u8 = undefined;
        try std.testing.expectEqualSlices(u8, from_json_bytes.written(), try zerde.cbor.canonicalizeIntoWith(&dst, &scratch, body.items, .{ .normalize_negative_zero = true }));
    }
    // A strict read of frames and stored values that refuses -0.0 takes what was stored.
    const stored = try zerde.cbor.parseSliceWith(Real, allocator, from_json_bytes.written(), .{}, refuse_strict);
    try std.testing.expect(stored.v == 0 and !std.math.signbit(stored.v));
    // And the same read refuses the body itself.
    try std.testing.expectError(error.NegativeZero, zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x80, 0x00 }, .{}, refuse_strict));
}

/// A value written by a hook, whose encoder is the one the write config sets up: it writes -0.0 and a raw item that holds one.
const ZeroHook = struct {
    raw: bool,

    pub fn zerdeEncode(self: ZeroHook, encoder: anytype) anyerror!void {
        if (self.raw) return encoder.writeRaw(&.{ 0xf9, 0x80, 0x00 });
        try encoder.writeFloat(-0.0);
    }
};

test "the encoder a hook is given normalizes -0.0 and refuses a raw item that holds it, as the write config says" {
    const Hooked = struct { z: ZeroHook };
    var out = try writeCbor(Hooked{ .z = .{ .raw = false } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true });
    defer out.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0xf9, 0x00, 0x00 }, out.written());
    var kept = try writeCbor(Hooked{ .z = .{ .raw = false } }, .{}, .{ .deterministic = true });
    defer kept.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0xf9, 0x80, 0x00 }, kept.written());
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.NegativeZero, zerde.cbor.serializeWith(&sink.writer, Hooked{ .z = .{ .raw = true } }, .{}, .{ .deterministic = true, .normalize_negative_zero = true }));
}

test "a resumable write normalizes -0.0 and refuses a Raw that holds it, for any window" {
    const cfg = .{ .deterministic = true, .normalize_negative_zero = true };
    try expectWindows(zerde.cbor, ZeroFloats, .{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg);
    const min = zerde.resumable.Writer(zerde.cbor, ZeroFloats, .{}, cfg).min_window;
    const got = try writeInWindows(zerde.cbor, ZeroFloats, .{ .h = -0.0, .s = -0.0, .d = -0.0 }, .{}, cfg, min);
    defer allocator.free(got);
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0x61, 'd', 0xf9, 0x00, 0x00, 0x61, 'h', 0xf9, 0x00, 0x00, 0x61, 's', 0xf9, 0x00, 0x00 }, got);
    const Boxed = struct { raw: zerde.cbor.Raw };
    const holds = Boxed{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0xf9, 0x80, 0x00 } } };
    const raw_min = zerde.resumable.Writer(zerde.cbor, Boxed, .{}, cfg).min_window;
    try std.testing.expectError(error.NegativeZero, writeInWindows(zerde.cbor, Boxed, holds, .{}, cfg, raw_min + 8));
}
