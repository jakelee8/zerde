//! The CBOR reader and writer: well-formed input, strict mode, limits, and trusted text.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const expectCborBytes = support.expectCborBytes;
const expectCborError = support.expectCborError;
const Probe = support.Probe;
const Blob = support.Blob;
const Real = support.Real;
const Keyed = support.Keyed;
const Op = support.Op;
const expectStrict = support.expectStrict;
const FramedJson = support.FramedJson;
const WithExtras = support.WithExtras;
const expectProfile = support.expectProfile;

// ---- any well-formed input is read; output stays deterministic ------------------------------------

const Mixed = struct { big: u8, text: []const u8, ratio: f32, list: []const u16 };

test "non-minimal heads, other float widths, unsorted keys and indefinite lengths all read" {
    const input = [_]u8{
        0xd9, 0xd9, 0xf7, // self-described CBOR
        0xbf, // an indefinite map
        0x78, 0x04, 't', 'e', 'x', 't', // a key with a one-byte length it did not need
        0x7f, 0x62, 'h', 'i', 0x61, '!', 0xff, // a chunked string
        0x63, 'b', 'i', 'g', 0x19, 0x00, 0x05, // 5 in two bytes
        0x65, 'r', 'a', 't', 'i', 'o', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0, // 1.5 as a double
        0x64, 'l', 'i', 's', 't', 0x9f, 0x01, 0x1a, 0x00, 0x00, 0x00, 0x02, 0xff, // an indefinite array, 2 in four bytes
        0xff,
    };
    const decoded = try zerde.cbor.parseSlice(Mixed, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(u8, 5), decoded.big);
    try std.testing.expectEqualStrings("hi!", decoded.text);
    try std.testing.expectEqual(@as(f32, 1.5), decoded.ratio);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2 }, decoded.list);

    // Reading changes nothing about writing: the deterministic form is one byte string.
    try expectCborBytes(&.{
        0xa4,
        0x63,
        'b',
        'i',
        'g',
        0x05,
        0x64,
        'l',
        'i',
        's',
        't',
        0x82,
        0x01,
        0x02,
        0x64,
        't',
        'e',
        'x',
        't',
        0x63,
        'h',
        'i',
        '!',
        0x65,
        'r',
        'a',
        't',
        'i',
        'o',
        0xf9,
        0x3e,
        0x00,
    }, decoded, .{}, .{ .deterministic = true });
}

test "the same value in every legal spelling ends as one deterministic encoding" {
    const Pair = struct { n: i32, f: f64 };
    const spellings = [_][]const u8{
        &.{ 0xa2, 0x61, 'n', 0x20, 0x61, 'f', 0xf9, 0x3e, 0x00 },
        &.{ 0xa2, 0x61, 'f', 0xfa, 0x3f, 0xc0, 0x00, 0x00, 0x61, 'n', 0x38, 0x00 },
        &.{ 0xbf, 0x61, 'f', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0, 0x61, 'n', 0x3a, 0x00, 0x00, 0x00, 0x00, 0xff },
        &.{ 0xb8, 0x02, 0x61, 'n', 0x3b, 0, 0, 0, 0, 0, 0, 0, 0, 0x78, 0x01, 'f', 0xf9, 0x3e, 0x00 },
    };
    for (spellings) |spelling| {
        const decoded = try zerde.cbor.parseSlice(Pair, allocator, spelling);
        try std.testing.expectEqual(Pair{ .n = -1, .f = 1.5 }, decoded);
        try expectCborBytes(&.{ 0xa2, 0x61, 'f', 0xf9, 0x3e, 0x00, 0x61, 'n', 0x20 }, decoded, .{}, .{ .deterministic = true });
    }
}

test "CBOR refuses what is not well-formed" {
    try expectCborError(u8, error.InvalidAdditionalInfo, &.{0x1c}); // reserved additional information
    try expectCborError(u8, error.InvalidAdditionalInfo, &.{0x1f}); // an indefinite integer
    try expectCborError(Probe, error.InvalidAdditionalInfo, &.{ 0xa1, 0x61, 'x', 0xff }); // a break where a value belongs
    try expectCborError(Probe, error.InvalidAdditionalInfo, &.{ 0xbf, 0x61, 'x', 0xff }); // an indefinite map missing its last value
    try expectCborError(Probe, error.InvalidSimpleValue, &.{ 0xa1, 0x61, 'x', 0xf8, 0x10 }); // a two-byte spelling of a one-byte simple value
    try expectCborError(Probe, error.UnexpectedEndOfInput, &.{ 0xa1, 0x61, 'x' });
    try expectCborError(Probe, error.UnexpectedEndOfInput, &.{ 0xbf, 0x61, 'x', 0x01 });
    try expectCborError(u8, error.TrailingCharacters, &.{ 0x01, 0x02 });
    // A deserializer asked for a byte string refuses a text string.
    var text = try zerde.cbor.sliceDeserializer(allocator, &.{ 0x61, 'a' }, .{});
    defer text.deinit(allocator);
    try std.testing.expectError(error.UnexpectedType, text.readBytes(allocator));
    // A simple value of 32 or more is well-formed, and skipped.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xf8, 0x20 });
}

test "a tag other than self-described CBOR is not read through" {
    try expectCborError(Probe, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x05 }); // epoch time around the field
    try expectCborError(u32, error.UnexpectedTag, &.{ 0xc2, 0x41, 0x05 }); // a bignum
    const self_described = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xd9, 0xd9, 0xf7, 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x05 });
    try std.testing.expectEqual(@as(?u8, 5), self_described.a);
    // A skipped value may be tagged, however deeply.
    const skipped = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x61, 'x', 0xc1, 0x81, 0xc2, 0x41, 0x05, 0x61, 'a', 0x07 });
    try std.testing.expectEqual(@as(?u8, 7), skipped.a);
}

test "a lenient struct read takes a key through tag 55799, as a union read does" {
    const text_key = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try std.testing.expectEqual(@as(?u8, 5), text_key.a);
    const twice = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x06 });
    try std.testing.expectEqual(@as(?u8, 6), twice.a);
    const Labelled = struct {
        a: ?u8 = null,
        pub const serde = .{ .fields = .{ .a = .{ .key = 1 } } };
    };
    const integer_key = try zerde.cbor.parseSlice(Labelled, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x01, 0x07 });
    try std.testing.expectEqual(@as(?u8, 7), integer_key.a);
    // The key is the one it wraps, so it repeats an untagged key of the same text or bytes.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa2, 0x41, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x02 });
    // The same holds in a skipped map and in a `Raw` item.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x41, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x01, 0x01, 0xd9, 0xd9, 0xf7, 0x81, 0x01, 0x02 });
    // Inside a key, as in an array or another tag, 55799 is dropped too.
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x01, 0x01, 0x81, 0xd9, 0xd9, 0xf7, 0x01, 0x02 });
    try expectCborError(Probe, error.DuplicateField, &.{ 0xa1, 0x61, 'x', 0xa2, 0xc1, 0x61, 'x', 0x01, 0xc1, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    try expectProfile(struct { r: zerde.cbor.Raw }, .{}, error.DuplicateField, &.{ 0xa1, 0x61, 'r', 0xa2, 0x61, 'x', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'x', 0x02 });
    // The tag head is counted once: map, tag, key and value are four items.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x41, 0x00, 0x01 }, .{}, .{ .limits = .{ .max_items = 4 } });
    // An unknown key behind the tag goes to the extras under its text.
    const extras = try zerde.cbor.parseSlice(WithExtras, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0xd9, 0xd9, 0xf7, 0x61, 'z', 0x02 });
    defer zerde.free(allocator, extras);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0x02 }, extras.rest.bytes);
    const extras_twice = try zerde.cbor.parseSlice(WithExtras, allocator, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'z', 0x02 });
    defer zerde.free(allocator, extras_twice);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'z', 0x02 }, extras_twice.rest.bytes);
    // A strict read refuses the tag.
    try expectStrict(Probe, error.UnexpectedTag, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
}

// ---- refuse NaN and infinity ----------------------------------------------------------------

test "refuse_non_finite turns NaN and infinity into an error, wherever they are" {
    const refuse: zerde.cbor.ReadConfig = .{ .refuse_non_finite = true };
    const nan_half = [_]u8{ 0xa1, 0x61, 'v', 0xf9, 0x7e, 0x00 };
    const inf_single = [_]u8{ 0xa1, 0x61, 'v', 0xfa, 0xff, 0x80, 0x00, 0x00 };
    const inf_double = [_]u8{ 0xa1, 0x61, 'v', 0xfb, 0x7f, 0xf0, 0, 0, 0, 0, 0, 0 };
    for ([_][]const u8{ &nan_half, &inf_single, &inf_double }) |input| {
        try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Real, allocator, input, .{}, refuse));
        // The default reads them.
        _ = try zerde.cbor.parseSliceWith(Real, allocator, input, .{}, .{});
    }
    // In a skipped value, in a skipped key, and in a dynamic value.
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0x81, 0xf9, 0x7c, 0x00 }, .{}, refuse));
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0xf9, 0x7e, 0x00, 0x01 }, .{}, refuse));
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x81, 0xf9, 0x7e, 0x00, 0x01 }, .{}, refuse));
    // Finite floats of every width are fine.
    const ok = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xf9, 0x3e, 0x00 }, .{}, refuse);
    try std.testing.expectEqual(@as(f64, 1.5), ok.v);
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xfa, 0x7f, 0x7f, 0xff, 0xff }, .{}, refuse);
    _ = try zerde.cbor.parseSliceWith(Real, allocator, &.{ 0xa1, 0x61, 'v', 0xfb, 0x7f, 0xef, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{}, refuse);
}

// ---- strict mode and limits --------------------------------------------------------------------------

test "strict reads accept exactly what the deterministic writer writes" {
    inline for (.{
        Blob{ .id = 1, .data = .{ .bytes = "\xff\x00" } },
        Keyed{ .f = 6, .e = 5, .d = 4, .c = 3, .b = 2, .a = 1 },
        Real{ .v = 1.5 },
        Real{ .v = 1.1 },
        Real{ .v = 100000.0 },
        Real{ .v = -0.0 },
        Real{ .v = std.math.inf(f64) },
        Real{ .v = std.math.nan(f64) },
        Mixed{ .big = 200, .text = "hello", .ratio = 0.5, .list = &.{ 1, 300, 65535 } },
    }) |value| {
        const T = @TypeOf(value);
        var out = try writeCbor(value, .{}, .{ .deterministic = true });
        defer out.deinit();
        const decoded = try zerde.cbor.parseSliceWith(T, allocator, out.written(), .{}, strict);
        defer zerde.free(allocator, decoded);
        // And it is a fixed point: strict reading then writing gives the same bytes.
        try expectCborBytes(out.written(), decoded, .{}, .{ .deterministic = true });
    }
    // A union, a nested array and negative integers.
    var out = try writeCbor(Op{ .put = .{ .a = 3 } }, .{}, .{ .deterministic = true });
    defer out.deinit();
    _ = try zerde.cbor.parseSliceWith(Op, allocator, out.written(), .{}, strict);
    const nested = try zerde.cbor.parseSliceWith([]const []const i64, allocator, &.{ 0x82, 0x82, 0x20, 0x38, 0x64, 0x80 }, .{}, strict);
    defer zerde.free(allocator, nested);
}

test "strict refuses a head that is longer than it needs to be" {
    try expectStrict(u8, error.NonDeterministicEncoding, &.{ 0x18, 0x05 });
    try expectStrict(u32, error.NonDeterministicEncoding, &.{ 0x19, 0x00, 0xff });
    try expectStrict(u32, error.NonDeterministicEncoding, &.{ 0x1a, 0x00, 0x00, 0xff, 0xff });
    try expectStrict(u64, error.NonDeterministicEncoding, &.{ 0x1b, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff });
    try expectStrict(i8, error.NonDeterministicEncoding, &.{ 0x38, 0x05 });
    try expectStrict([]const u8, error.NonDeterministicEncoding, &.{ 0x78, 0x01, 'a' });
    try expectStrict([]const u16, error.NonDeterministicEncoding, &.{ 0x98, 0x01, 0x01 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xb8, 0x00 });
    // The shortest form of each width is fine.
    _ = try zerde.cbor.parseSliceWith(u8, allocator, &.{ 0x18, 0x18 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u16, allocator, &.{ 0x19, 0x01, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u32, allocator, &.{ 0x1a, 0x00, 0x01, 0x00, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(u64, allocator, &.{ 0x1b, 0, 0, 0, 1, 0, 0, 0, 0 }, .{}, strict);
}

test "strict refuses indefinite lengths and tags" {
    try expectStrict([]const u16, error.NonDeterministicEncoding, &.{ 0x9f, 0x01, 0xff });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xbf, 0xff });
    try expectStrict([]const u8, error.NonDeterministicEncoding, &.{ 0x7f, 0x61, 'a', 0xff });
    try expectStrict(zerde.ByteString, error.NonDeterministicEncoding, &.{ 0x5f, 0x41, 0x01, 0xff });
    try expectStrict(u8, error.UnexpectedTag, &.{ 0xc1, 0x05 });
    try expectStrict(u8, error.UnexpectedTag, &.{ 0xd9, 0xd9, 0xf7, 0x05 });
    try expectStrict(Probe, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x05 }); // a skipped value
    // Lenient takes all of them.
    _ = try zerde.cbor.parseSlice(u8, allocator, &.{ 0xd9, 0xd9, 0xf7, 0x05 });
}

test "strict refuses a float that is not in its shortest width" {
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x3f, 0xc0, 0x00, 0x00 }); // 1.5 as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 }); // 1.5 as double
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0 }); // 1.0 as double
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x7f, 0x80, 0x00, 0x00 }); // infinity as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xfa, 0x7f, 0xc0, 0x00, 0x00 }); // NaN as single
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xf9, 0x7e, 0x01 }); // a NaN with a payload
    try expectStrict(f64, error.NonDeterministicEncoding, &.{ 0xf9, 0xfe, 0x00 }); // a NaN with a sign
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa1, 0x61, 'x', 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 }); // skipped
    // A value that needs the width it has is fine.
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xfa, 0x47, 0xc3, 0x50, 0x00 }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xfb, 0x3f, 0xf1, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9a }, .{}, strict);
    _ = try zerde.cbor.parseSliceWith(f64, allocator, &.{ 0xf9, 0x80, 0x00 }, .{}, strict);
    // Lenient takes the long spellings.
    _ = try zerde.cbor.parseSlice(f64, allocator, &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 });
}

test "strict needs map keys in ascending order of their encoded bytes, with none repeated" {
    // "b" before "a"; and a longer key before a shorter one.
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x62, 'a', 'a', 0x00, 0x61, 'z', 0x00 });
    try expectStrict(Probe, error.DuplicateField, &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x02, 0x00, 0x01, 0x00 }); // integer keys
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x20, 0x00, 0x01, 0x00 }); // -1 sorts after 1
    // In a skipped value.
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa1, 0x61, 'x', 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
    try expectStrict(Probe, error.NonDeterministicEncoding, &.{ 0xa2, 0x61, 'x', 0x00, 0x61, 'a', 0x01 });
    // Ascending is fine, mixing types as the major types sort.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa3, 0x01, 0x00, 0x20, 0x00, 0x61, 'x', 0x00 }, .{}, strict);
    // Lenient takes any order.
    _ = try zerde.cbor.parseSlice(Probe, allocator, &.{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0x00 });
}

// ---- text known to be valid is not checked again ----------------------------------------------------------

test "trusted_text skips the UTF-8 check on read, in both formats, and nothing else" {
    const Text = struct { s: []const u8 };
    const cbor_plain = [_]u8{ 0xa1, 0x61, 's', 0x62, 'a', 0xff };
    const cbor_chunked = [_]u8{ 0xa1, 0x61, 's', 0x7f, 0x61, 0xff, 0xff };
    inline for (.{ &cbor_plain, &cbor_chunked }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, input));
        const parsed = try zerde.cbor.parseSliceWith(Text, allocator, input, .{}, .{ .trusted_text = true });
        defer zerde.free(allocator, parsed);
        try std.testing.expect(std.mem.indexOfScalar(u8, parsed.s, 0xff) != null);
    }
    const aliased = try zerde.cbor.parseSliceAliasedWith(Text, allocator, &cbor_plain, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0xff }, aliased.s);
    // A read from a stream copies the input and still skips the check.
    var stream: std.Io.Reader = .fixed(&cbor_plain);
    const streamed = try zerde.cbor.deserializeWith(Text, allocator, &stream, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, streamed);
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0xff }, streamed.s);
    // Strict mode still refuses the other things it refuses, and a text key is read too.
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Text, allocator, &.{ 0xbf, 0x61, 's', 0x61, 'a', 0xff }, .{}, .{ .trusted_text = true, .mode = .strict }));
    const skipped = try zerde.cbor.parseSliceWith(Text, allocator, &.{ 0xa2, 0x61, 's', 0x61, 'a', 0x62, 'x', 0xff, 0x00 }, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, skipped);
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, &.{ 0xa2, 0x61, 's', 0x61, 'a', 0x62, 'x', 0xff, 0x00 }));
    // The pull reader and Raw take it too.
    var pull = try zerde.cbor.pullReader(allocator, &cbor_plain, .{ .trusted_text = true });
    defer pull.deinit();
    while (try pull.next()) |_| {}
    const Held = struct { s: zerde.cbor.Raw };
    const raw = try zerde.cbor.parseSliceWith(Held, allocator, &cbor_plain, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, raw);

    // JSON: plain and escaped runs.
    const plain = "{\"s\":\"a\xff\"}";
    const escaped = "{\"s\":\"\\n\xff\\t\"}";
    inline for (.{ plain, escaped }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.json.parseSlice(Text, allocator, input));
        const parsed = try zerde.json.parseSliceWith(Text, allocator, input, .{}, .{ .trusted_text = true });
        defer zerde.free(allocator, parsed);
        try std.testing.expect(std.mem.indexOfScalar(u8, parsed.s, 0xff) != null);
    }
    // Escapes and control characters are still checked.
    try std.testing.expectError(error.InvalidStringEscape, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"\\q\"}", .{}, .{ .trusted_text = true }));
    try std.testing.expectError(error.InvalidStringCharacter, zerde.json.parseSliceWith(Text, allocator, "{\"s\":\"\x01\"}", .{}, .{ .trusted_text = true }));
    var json_pull = try zerde.json.pullReader(allocator, plain, .{ .trusted_text = true });
    defer json_pull.deinit();
    while (try json_pull.next()) |_| {}
    // A Raw written back is checked in full, trusted or not.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, FramedJson{ .id = 1, .meta = .{ .bytes = "\"\xff\"" } }, .{}, .{ .trusted_text = true }));
}

test "trusted_text skips the UTF-8 check of the chunks of an indefinite-length text key" {
    const Text = struct { s: []const u8 };
    // The unknown key is the chunk 0xff, in an indefinite-length text string; the known key follows.
    const input = [_]u8{ 0xa2, 0x7f, 0x61, 0xff, 0xff, 0x01, 0x61, 's', 0x61, 'a' };
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Text, allocator, &input));
    const parsed = try zerde.cbor.parseSliceWith(Text, allocator, &input, .{}, .{ .trusted_text = true });
    defer zerde.free(allocator, parsed);
    try std.testing.expectEqualSlices(u8, "a", parsed.s);
}

test "trusted_text skips the UTF-8 check on write" {
    const Text = struct { s: []const u8 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, Text{ .s = "\xff" }, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, &.{ 0xbf, 0x61, 's', 0x61, 0xff, 0xff }, out.written());
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{}));
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.json, &out.writer, Text{ .s = "\xff" }, .{}, .{ .trusted_text = true });
    try std.testing.expectEqualSlices(u8, "{\"s\":\"\xff\"}", out.written());
    // The value writers and the hook encoders follow the config too.
    out.clearRetainingCapacity();
    var cbor = zerde.cbor.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer cbor.deinit();
    try cbor.writeText("\xff");
    var checking = zerde.cbor.valueWriter(allocator, &out.writer, .{});
    defer checking.deinit();
    try std.testing.expectError(error.InvalidUtf8, checking.writeText("\xff"));
    var json = zerde.json.valueWriter(allocator, &out.writer, .{ .trusted_text = true });
    defer json.deinit();
    try json.writeText("\xff");
    const Hook = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.writeText("\xff");
        }
    };
    out.clearRetainingCapacity();
    try zerde.serializeWith(zerde.cbor, &out.writer, Hook{}, .{}, .{ .trusted_text = true });
    try zerde.serializeWith(zerde.json, &out.writer, Hook{}, .{}, .{ .trusted_text = true });
    try std.testing.expectError(error.InvalidUtf8, zerde.serializeWith(zerde.json, &out.writer, Hook{}, .{}, .{}));
}
