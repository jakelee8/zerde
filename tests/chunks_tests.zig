//! Strict CBOR read in chunks.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const WireEffect = support.WireEffect;
const WireMsg = support.WireMsg;
const sampleMsg = support.sampleMsg;
const chunk_read = support.chunk_read;
const readInChunks = support.readInChunks;
const deterministicBytes = support.deterministicBytes;
const ChunkInner = support.ChunkInner;
const ChunkKind = support.ChunkKind;
const ChunkLevel = support.ChunkLevel;
const ChunkChoice = support.ChunkChoice;
const ChunkInts = support.ChunkInts;
const ChunkMeta = support.ChunkMeta;
const sampleChunkMeta = support.sampleChunkMeta;
const chunkedOutcome = support.chunkedOutcome;
const wire = support.wire;
const Region = support.Region;
const expectChunked = support.expectChunked;
const expectWireChunks = support.expectWireChunks;
const expectRefusedInChunks = support.expectRefusedInChunks;

// ---- strict CBOR read in chunks, resumably ---------------------------------------------------------------------

test "a resumable read gives the value of the whole strict read, for every way the input is cut" {
    try expectChunked(WireMsg, .{}, chunk_read, sampleMsg());
    try expectChunked(WireMsg, .{}, chunk_read, .{ .id = .{ 0, 0, 0, 0 }, .effects = &.{}, .grid = &.{}, .pair = .{ 0, 65535 } });
}

/// A struct of one field `d` of type `Inner`, read with no unknown member.
fn OneFieldOf(comptime Inner: type) type {
    return struct {
        d: Inner,
        pub const serde = .{ .deny_unknown_fields = true };
    };
}

const DeepLeaf = struct {
    a_field_name_longer_than_any_other: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

/// `DeepLeaf` inside `levels` structs.
fn DeepOf(comptime levels: usize) type {
    return if (levels == 0) DeepLeaf else OneFieldOf(DeepOf(levels - 1));
}

test "a resumable read sizes its key buffer and frames over the whole type, however deep the longest name is" {
    // Seventeen structs, the longest name in the innermost.
    const D0 = DeepOf(16);
    try expectChunked(D0, .{}, chunk_read, std.mem.zeroes(D0));
}

test "a resumable read of every kind of field gives the whole read's value, for every way the input is cut" {
    var value = sampleChunkMeta();
    try expectChunked(ChunkMeta, .{}, chunk_read, value);
    // The optional fields absent, a sorted map empty.
    value.opt_raw = null;
    value.maybe = null;
    value.labels = .{ .entries = &.{} };
    try expectChunked(ChunkMeta, .{}, chunk_read, value);
}

test "a resumable decode into the wire layout is the value of the whole decode, in a region of exactly its bound" {
    const used = try expectWireChunks(WireMsg, .{}, chunk_read, sampleMsg());
    try std.testing.expect(used > 0);
    // Every string and list at its bound: the most the config lets the schema take.
    const long_put: WireEffect = .{ .put = .{ .key = .{ .bytes = "kkkkkkkk" }, .kind = "tttttttttttttttt", .revision = std.math.maxInt(u64), .meta = "mmmmmmmmmmmmmmmm", .note = .{ .bytes = "nnnnnnnn" }, .level = .high, .ratio = 1.5, .flag = true } };
    const effects = [_]WireEffect{ long_put, long_put, long_put, long_put };
    const row = [_]u16{ 1, 2, 3, 4 };
    const grid = [_][]const u16{ &row, &row, &row };
    const biggest: WireMsg = .{ .id = .{ 255, 255, 255, 255 }, .effects = &effects, .grid = &grid, .pair = .{ 1, 2 }, .first = long_put };
    const biggest_used = try expectWireChunks(WireMsg, .{}, chunk_read, biggest);
    try std.testing.expect(biggest_used <= wire.sizes(.resumable, WireMsg, .{}, chunk_read).output);
    // A region one byte short of what this input takes is refused, and nothing is written past it.
    const input = try deterministicBytes(WireMsg, .{}, biggest);
    defer allocator.free(input);
    var region: Region = .{};
    var decoder: wire.Resumable(WireMsg, .{}, chunk_read) = .init(region.bytes[0 .. biggest_used - 1], region.base());
    try std.testing.expectError(error.OutOfMemory, decoder.feed(input));
    // The input of a whole-input decode is in the region; the resumable decode keeps none of it.
    try std.testing.expect(wire.sizes(.resumable, WireMsg, .{}, chunk_read).output < wire.sizes(.{ .whole = zerde.cbor }, WireMsg, .{}, chunk_read).output + 4096);
}

/// `ChunkMeta` without the pointer, which has no wire layout.
const ChunkWire = struct {
    name: []const u8,
    kind: ChunkKind,
    level: ChunkLevel,
    ratio: f64,
    small: f32,
    flag: bool,
    count: i64,
    digest: [8]u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    opt_raw: ?zerde.cbor.Raw = null,
    maybe: ?ChunkInner = null,
    labels: zerde.SortedMap(u32) = .{ .entries = &.{} },
    choices: []const ChunkChoice,
    ints: []const ChunkInts,
    nested: []const []const ChunkInner,
    fixed: [3]ChunkInner,
    pub const serde = ChunkMeta.serde;
};

test "a resumable decode into the wire layout holds a Raw, a sorted map and its keys in the bound of the region" {
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 200, .max_input_bytes = 4096 } };
    const meta = sampleChunkMeta();
    var value: ChunkWire = undefined;
    inline for (@typeInfo(ChunkWire).@"struct".field_names) |name| @field(value, name) = @field(meta, name);
    const used = try expectWireChunks(ChunkWire, .{}, read, value);
    try std.testing.expect(used > value.raw.bytes.len);
    // The Raw and the keys are charged: without a bound for the Raw's string the type has none, and the bound follows the config.
    const sizes = comptime wire.sizes(.resumable, ChunkWire, .{}, read);
    const lenient: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 200, .max_input_bytes = 1024 } };
    try std.testing.expect(wire.sizes(.resumable, ChunkWire, .{}, lenient).output <= sizes.output);
    try std.testing.expect(sizes.output > wire.sizes(.{ .whole = zerde.cbor }, ChunkWire, .{}, read).output);
}

const ChunkStrict = struct {
    a: u8,
    b: ?[]const u8 = null,
    c: []const u8,
    d: ChunkKind,
    e: [2]u8,
    f: ?ChunkInner = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .a = .{ .min = 1, .max = 200 },
        .b = .{ .optional = .absent, .max_len = 4 },
        .c = .{ .min_len = 1, .max_len = 6 },
        .f = .{ .optional = .absent },
    } };
};

test "a resumable read refuses what the strict read refuses, with the same error, however the input is cut" {
    const valid = [_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try readInChunks(ChunkStrict, .{}, chunk_read, arena, &valid, &.{ 3, 9 });
    try std.testing.expectEqual(@as(u8, 5), ok.a);
    try std.testing.expectEqualStrings("hi", ok.c);
    try std.testing.expectEqual(ChunkKind.alpha, ok.d);
    try std.testing.expectEqual([2]u8{ 1, 2 }, ok.e);
    try std.testing.expect(ok.b == null and ok.f == null);

    const head = [_]u8{ 0xa4, 0x61, 'a' };
    const c_d_e = [_]u8{ 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 };
    const Case = struct { err: anyerror, input: []const u8 };
    const cases = [_]Case{
        .{ .err = error.NonDeterministicEncoding, .input = &(head ++ [_]u8{ 0x18, 0x05 } ++ c_d_e) }, // a head longer than it needs to be
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa4, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'a', 0x05, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // keys out of order
        .{ .err = error.DuplicateField, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'a', 0x06, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // a key twice
        .{ .err = error.UnknownField, .input = &(valid ++ [_]u8{ 0x61, 'z', 0x01 }) }, // not counted in the head, so see below
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02, 0x61, 'z', 0x01 } }, // a key no field has
        .{ .err = error.MissingField, .input = &[_]u8{ 0xa3, 0x61, 'a', 0x05, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // c is required
        .{ .err = error.UnexpectedTag, .input = &(head ++ [_]u8{ 0xc1, 0x05 } ++ c_d_e) },
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x7f, 0x62, 'h', 'i', 0xff, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // an indefinite string
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 0xff, 0xff, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        .{ .err = error.ValueOutOfRange, .input = &(head ++ [_]u8{0x00} ++ c_d_e) }, // below min
        .{ .err = error.ValueOutOfRange, .input = &(head ++ [_]u8{ 0x18, 0xc9 } ++ c_d_e) }, // above max
        .{ .err = error.IntegerOverflow, .input = &(head ++ [_]u8{ 0x19, 0x03, 0xe8 } ++ c_d_e) }, // does not fit u8
        .{ .err = error.UnexpectedType, .input = &(head ++ [_]u8{ 0x61, 'x' } ++ c_d_e) }, // text for an integer
        .{ .err = error.UnexpectedType, .input = &(head ++ [_]u8{ 0xf9, 0x3c, 0x00 } ++ c_d_e) }, // a float for an integer
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x67, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // over max_len
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x60, 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // under min_len
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x64, 'z', 'e', 't', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        .{ .err = error.LengthMismatch, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x41, 0x01 } }, // a byte array of the wrong length
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'b', 0xf6, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // null where only absence is allowed
        .{ .err = error.LengthOutOfBounds, .input = &[_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'b', 0x65, 'a', 'b', 'c', 'd', 'e', 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } }, // an optional's text over max_len
        .{ .err = error.UnexpectedType, .input = &[_]u8{0x05} }, // not a map
        .{ .err = error.TrailingCharacters, .input = &(valid ++ [_]u8{0x00}) },
        .{ .err = error.UnexpectedEndOfInput, .input = &.{} },
        .{ .err = error.UnexpectedEndOfInput, .input = valid[0 .. valid.len - 1] },
        .{ .err = error.UnexpectedEndOfInput, .input = &[_]u8{ 0xa4, 0x61, 'a' } },
    };
    for (cases, 0..) |case, number| {
        // The fourth case has the map's head of four entries and a fifth: after the four, the value is complete and the rest is trailing.
        const expected = if (number == 3) error.TrailingCharacters else case.err;
        expectRefusedInChunks(ChunkStrict, .{}, chunk_read, expected, case.input) catch |err| {
            std.debug.print("case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read keeps to the limits of the config across chunks" {
    const Nested = struct {
        v: []const []const u16,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // {"v": [[1, 2], [3]]}: the heads are the map, its key, the array, two arrays inside it and three numbers: eight items, three containers deep.
    const nested = [_]u8{ 0xa1, 0x61, 'v', 0x82, 0x82, 0x01, 0x02, 0x81, 0x03 };
    const items_ok: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 8 } };
    const items_short: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 7 } };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try readInChunks(Nested, .{}, items_ok, arena, &nested, &.{4});
    try expectRefusedInChunks(Nested, .{}, items_short, error.TooManyItems, &nested);
    // The count is of the whole stream, not of each chunk.
    var one_by_one: std.ArrayList(usize) = .empty;
    defer one_by_one.deinit(allocator);
    for (1..nested.len) |cut| try one_by_one.append(allocator, cut);
    try std.testing.expectError(error.TooManyItems, readInChunks(Nested, .{}, items_short, arena, &nested, one_by_one.items));
    // Depth: the map, the array and the arrays inside it are three containers.
    _ = try readInChunks(Nested, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 3 } }, arena, &nested, &.{5});
    try expectRefusedInChunks(Nested, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 2 } }, error.CborNestingTooDeep, &nested);

    // A string over max_string_len, and over a field's own max_len, which says which.
    const Texts = struct {
        plain: []const u8,
        capped: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .capped = .{ .max_len = 2 } } };
    };
    // Keys of a map are in order of their encoded form: "plain" (5) before "capped" (6).
    const texts = [_]u8{ 0xa2, 0x65, 'p', 'l', 'a', 'i', 'n', 0x64, 'a', 'b', 'c', 'd', 0x66, 'c', 'a', 'p', 'p', 'e', 'd', 0x60 };
    try expectRefusedInChunks(Texts, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 3 } }, error.StringTooLong, &texts);
    const capped_long = [_]u8{ 0xa2, 0x65, 'p', 'l', 'a', 'i', 'n', 0x60, 0x66, 'c', 'a', 'p', 'p', 'e', 'd', 0x63, 'a', 'b', 'c' };
    try expectRefusedInChunks(Texts, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8 } }, error.LengthOutOfBounds, &capped_long);
    // max_len under max_string_len is the field's error; over it, the config's.
    try expectRefusedInChunks(Texts, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 2 } }, error.StringTooLong, &capped_long);

    // The stream is bounded by max_input_bytes whatever the chunks are, and exactly that much is accepted.
    const Scalar = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const scalar = [_]u8{ 0xa1, 0x61, 'n', 0x05 };
    _ = try readInChunks(Scalar, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_input_bytes = scalar.len } }, arena, &scalar, &.{ 1, 2, 3 });
    try std.testing.expectError(error.InputTooLarge, readInChunks(Scalar, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_input_bytes = scalar.len - 1 } }, arena, &scalar, &.{ 1, 2, 3 }));
    var decoder = zerde.resumable.Decoder(Scalar, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_input_bytes = scalar.len } }).init(.{}, arena);
    try std.testing.expect(!(try decoder.feed(scalar[0..3])));
    try std.testing.expectError(error.InputTooLarge, decoder.feed(&[_]u8{ 0x05, 0x00 }));
    // A container that claims more than the stream may still hold is refused at its head, as the whole read refuses one that
    // claims more than the input has.
    try std.testing.expectError(error.UnexpectedEndOfInput, readInChunks(Nested, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_input_bytes = nested.len - 1 } }, arena, &nested, one_by_one.items));
}

test "a resumable read refuses a length the stream cannot hold before it allocates for it" {
    const Big = struct {
        list: []const u64,
        text: []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // A list of a million items, and a string of a million bytes, in a stream that may be 4 KiB.
    const list_claim = [_]u8{ 0xa1, 0x64, 'l', 'i', 's', 't', 0x9a, 0x00, 0x0f, 0x42, 0x40 };
    const small: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_input_bytes = 4096 } };
    const text_claim = [_]u8{ 0xa1, 0x64, 't', 'e', 'x', 't', 0x7a, 0x00, 0x0f, 0x42, 0x40 };
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for ([_][]const u8{ &list_claim, &text_claim }) |input| {
        for (0..input.len + 1) |cut| {
            const got = chunkedOutcome(Big, .{}, small, failing.allocator(), input, &.{cut});
            try std.testing.expect(got == .err);
            // Not "out of memory": the claim is refused first, with what the whole-input read says of it.
            try std.testing.expectEqual(error.UnexpectedEndOfInput, got.err);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);

    // A bound of the field is checked before the allocation too, and a Raw holds no more than its bound, whatever it says it is.
    const Held = struct {
        text: []const u8,
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .text = .{ .max_len = 8 }, .raw = .{ .max_len = 64 } } };
    };
    const claim_over_bound = [_]u8{ 0xa1, 0x64, 't', 'e', 'x', 't', 0x78, 0xff };
    var backing = std.heap.ArenaAllocator.init(allocator);
    defer backing.deinit();
    var counting = std.testing.FailingAllocator.init(backing.allocator(), .{});
    for (0..claim_over_bound.len + 1) |cut| {
        const got = chunkedOutcome(Held, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }, counting.allocator(), &claim_over_bound, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
    // A Raw of 4000 bytes (an array of zeros) is refused when it passes 64, having held at most a little more than that.
    var big_raw: std.ArrayList(u8) = .empty;
    defer big_raw.deinit(allocator);
    try big_raw.appendSlice(allocator, &.{ 0xa2, 0x63, 'r', 'a', 'w', 0x99, 0x0f, 0xa0 });
    try big_raw.appendNTimes(allocator, 0x00, 4000);
    counting = std.testing.FailingAllocator.init(backing.allocator(), .{});
    for ([_]usize{ 0, 8, 100, 2000 }) |cut| {
        const got = chunkedOutcome(Held, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict }, counting.allocator(), big_raw.items, &.{cut});
        try std.testing.expect(got == .err);
    }
    try std.testing.expect(counting.allocated_bytes < 4 * 4 * 200);
}

test "a resumable read honours trusted_text and refuse_non_finite as the whole read does" {
    const Holder = struct {
        t: []const u8,
        raw: zerde.cbor.Raw,
        f: f64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    // Keys in encoded order: "f", "t", "raw".
    const bad_text = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x62, 0xff, 0xff, 0x63, 'r', 'a', 'w', 0x01 };
    const bad_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x62, 0xff, 0xff };
    const nan_field = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x7e, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0x01 };
    const nan_raw = [_]u8{ 0xa3, 0x61, 'f', 0xf9, 0x3c, 0x00, 0x61, 't', 0x61, 'x', 0x63, 'r', 'a', 'w', 0xf9, 0x7e, 0x00 };
    try expectRefusedInChunks(Holder, .{}, strict, error.InvalidUtf8, &bad_text);
    try expectRefusedInChunks(Holder, .{}, strict, error.InvalidUtf8, &bad_raw);
    const trusted: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .trusted_text = true };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ &bad_text, &bad_raw }) |input| {
        const whole = try zerde.cbor.parseSliceWith(Holder, arena, input, .{}, trusted);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, trusted, arena, input, &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
    // A float that is not finite is a value by default, and refused when the config says so, in a field and inside a Raw.
    for ([_][]const u8{ &nan_field, &nan_raw }) |input| {
        try expectRefusedInChunks(Holder, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .refuse_non_finite = true }, error.NonFiniteFloat, input);
        const whole = try zerde.cbor.parseSliceWith(Holder, arena, input, .{}, strict);
        for (0..input.len + 1) |cut| {
            const got = try readInChunks(Holder, .{}, strict, arena, input, &.{cut});
            // A NaN is not equal to itself, so the parts are compared.
            try std.testing.expectEqual(std.math.isNan(whole.f), std.math.isNan(got.f));
            try std.testing.expectEqualStrings(whole.t, got.t);
            try std.testing.expectEqualSlices(u8, whole.raw.bytes, got.raw.bytes);
        }
    }
}

const ChunkKeyed = struct {
    a: ?u8 = null,
    b: ??u8 = null,
    c: u8,
    d: ?u16,
    e: ?[]const u8 = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .a = .{ .key = 1, .optional = .absent },
        .b = .{ .key = 2 },
        .c = .{ .key = 3 },
        .d = .{ .key = -4, .optional = .nullable },
        .e = .{ .key = 5 },
    } };
};

test "a resumable read of integer keys, absent, null and nested optionals is the whole read's, for every cut" {
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .c = 1, .d = null });
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .a = 7, .b = @as(?u8, null), .c = 1, .d = 300, .e = "tail text over twenty-four bytes long" });
    try expectChunked(ChunkKeyed, .{}, chunk_read, .{ .a = 7, .b = @as(?u8, 9), .c = 255, .d = 65535, .e = null });
    // `d` is nullable: it must be present, and a read with no key for it says so.
    try expectRefusedInChunks(ChunkKeyed, .{}, chunk_read, error.MissingField, &[_]u8{ 0xa1, 0x03, 0x01 });
    // `a` is absent-only: a null is refused, where `e` takes it.
    try expectRefusedInChunks(ChunkKeyed, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa3, 0x01, 0xf6, 0x03, 0x01, 0x23, 0x00 });
}

test "a fixed array of owning elements frees the elements it read when a later one is refused" {
    const Pair = struct {
        v: [2][]const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // {"v": ["a", h'ffff']}: the second element is not text, after the first was copied. The testing allocator reports a leak.
    try std.testing.expectError(error.UnexpectedType, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x82, 0x61, 'a', 0x42, 0xff, 0xff }));
    try std.testing.expectError(error.InvalidUtf8, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x82, 0x61, 'a', 0x62, 0xff, 0xff }));
    try std.testing.expectError(error.UnexpectedToken, zerde.json.parseSlice(Pair, allocator, "{\"v\":[\"a\",1]}"));
    // An array that is too long for the type, which is found after the elements.
    try std.testing.expectError(error.LengthMismatch, zerde.cbor.parseSlice(Pair, allocator, &.{ 0xa1, 0x61, 'v', 0x83, 0x61, 'a', 0x61, 'b', 0x61, 'c' }));
}

const Wrapped = struct {
    inner: ?*const *const Wrapped = null,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .inner = .{ .optional = .absent } } };
};

test "a resumable read of a type that wraps each container in an optional and two pointers has room for it at the deepest nesting" {
    // Each level is an absent-only optional field, an optional, and two pointers around the struct that is the container: five
    // frames a level, which the state is sized for from the type, and the nesting is that of max_depth.
    inline for (.{ 1, 2, 5, 9 }) |depth| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        for (0..depth - 1) |_| try input.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r' });
        try input.append(allocator, 0xa0);
        const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = depth } };
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for ([_]usize{ 0, input.items.len / 2, input.items.len - 1 }) |cut| {
            const got = try readInChunks(Wrapped, .{}, read, arena, input.items, &.{cut});
            const again = try deterministicBytes(Wrapped, .{}, got);
            defer allocator.free(again);
            try std.testing.expectEqualSlices(u8, input.items, again);
        }
        // One more is too deep, as it is for the whole read.
        try input.insertSlice(allocator, 0, &.{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r' });
        try expectRefusedInChunks(Wrapped, .{}, read, error.CborNestingTooDeep, input.items);
    }
}

/// The value `input` reads as in pieces, for every cut, which must be `expected`.
fn expectValueInChunks(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, expected: T, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len + 1) |cut| {
        const got = try readInChunks(T, serde_cfg, read_cfg, arena, input, &.{cut});
        try std.testing.expectEqualDeep(expected, got);
    }
}

test "a resumable read of unions reads each form, and refuses the others as the whole read does" {
    // Bare name, and a map of one entry; a variant with a payload cannot be a bare name, nor one without a map entry.
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .bare, &[_]u8{ 0x64, 'b', 'a', 'r', 'e' });
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .{ .num = 5 }, &[_]u8{ 0xa1, 0x63, 'n', 'u', 'm', 0x05 });
    try expectValueInChunks(ChunkChoice, .{}, chunk_read, .{ .inner = .{ .a = 3 } }, &[_]u8{ 0xa1, 0x65, 'i', 'n', 'n', 'e', 'r', 0xa1, 0x61, 'a', 0x03 });
    const choice_errors = [_]struct { err: anyerror, input: []const u8 }{
        .{ .err = error.LengthMismatch, .input = &[_]u8{0xa0} }, // a map of no entry
        .{ .err = error.LengthMismatch, .input = &[_]u8{ 0xa2, 0x63, 'n', 'u', 'm', 0x05, 0x64, 't', 'e', 'x', 't', 0x61, 'x' } }, // two
        .{ .err = error.UnexpectedType, .input = &[_]u8{0x05} }, // a number where no variant has an integer key
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa1, 0x80, 0x00 } }, // a key that is not text or an integer
        .{ .err = error.UnexpectedType, .input = &[_]u8{0xf5} },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x63, 'z', 'z', 'z', 0x00 } }, // no variant of that name
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0x63, 'n', 'u', 'm' } }, // a variant with a payload, as a bare name
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x64, 'b', 'a', 'r', 'e', 0x00 } }, // one without, as a map entry
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x62, 0xff, 0xff } },
        .{ .err = error.UnexpectedEndOfInput, .input = &[_]u8{ 0xa1, 0x63, 'n', 'u' } },
    };
    for (choice_errors, 0..) |case, number| {
        expectRefusedInChunks(ChunkChoice, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("choice case {d}\n", .{number});
            return err;
        };
    }
    // Variants keyed by integers have no text name at all, so any text is longer than every name.
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .zero, &[_]u8{0x00});
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .{ .one = 9 }, &[_]u8{ 0xa1, 0x01, 0x09 });
    try expectValueInChunks(ChunkInts, .{}, chunk_read, .{ .three = .{ .a = 3 } }, &[_]u8{ 0xa1, 0x19, 0x01, 0x2c, 0xa1, 0x61, 'a', 0x03 });
    const ints_errors = [_]struct { err: anyerror, input: []const u8 }{
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x61, 0xc3 } }, // a text longer than any name, whose last sequence is cut
        .{ .err = error.InvalidUtf8, .input = &[_]u8{ 0x62, 0xff, 0x41 } },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0x62, 0xc3, 0xa9 } },
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{0x01} }, // a variant with a payload, as a bare integer
        .{ .err = error.InvalidEnumTag, .input = &[_]u8{ 0xa1, 0x07, 0x00 } },
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa1, 0xf9, 0x3c, 0x00, 0x00 } },
    };
    for (ints_errors, 0..) |case, number| {
        expectRefusedInChunks(ChunkInts, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("ints case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read of enums takes the name of an enum written as its name, and the number of one written as its number" {
    const ByNumber = struct {
        l: ChunkLevel,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const ByName = struct {
        k: ChunkKind,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const integers = .{ .enum_repr = .integer };
    try expectValueInChunks(ByNumber, integers, chunk_read, .{ .l = .low }, &[_]u8{ 0xa1, 0x61, 'l', 0x01 });
    try expectValueInChunks(ByName, .{}, chunk_read, .{ .k = .beta }, &[_]u8{ 0xa1, 0x61, 'k', 0x64, 'b', 'e', 't', 'a' });
    try expectValueInChunks(ByName, .{}, chunk_read, .{ .k = .gamma_long_name }, &[_]u8{ 0xa1, 0x61, 'k', 0x6f, 'g', 'a', 'm', 'm', 'a', '_', 'l', 'o', 'n', 'g', '_', 'n', 'a', 'm', 'e' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'k', 0x01 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0x63, 'l', 'o', 'w' });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'l', 0x05 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'l', 0x19, 0x01, 0x2c });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0xf9, 0x3c, 0x00 });
    try expectRefusedInChunks(ByNumber, integers, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'l', 0xf5 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'k', 0x64, 'z', 'e', 't', 'a' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidEnumTag, &[_]u8{ 0xa1, 0x61, 'k', 0x78, 0x1e, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', 'a', 'b', 'c', 'd' });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'k', 0x09 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'k', 0x41, 0x00 });
    try expectRefusedInChunks(ByName, .{}, chunk_read, error.InvalidUtf8, &[_]u8{ 0xa1, 0x61, 'k', 0x62, 0xc3, 0x28 });
}

test "a resumable read keys a struct by its encoded key, and orders a key that is none of its fields as the whole read does" {
    const input = [_]u8{ 0xa5, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02, 0x61, 'f' };
    // A tag, a text where bytes are due and bytes where text is due.
    const Case = struct { err: anyerror, input: []const u8 };
    const cases = [_]Case{
        .{ .err = error.UnexpectedTag, .input = &(input ++ [_]u8{ 0xc1, 0xa0 }) }, // before the value of an optional
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x62, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x62, 'a', 'b' } },
        .{ .err = error.UnexpectedType, .input = &[_]u8{ 0xa4, 0x61, 'a', 0x05, 0x61, 'c', 0x42, 'h', 'i', 0x61, 'd', 0x65, 'a', 'l', 'p', 'h', 'a', 0x61, 'e', 0x42, 0x01, 0x02 } },
        // A key that no field has: its place among the keys decides the error.
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa1, 0x01, 0x05 } }, // first
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x61, '0', 0x05 } }, // text before the key before it
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x01, 0x05 } }, // an integer after a text
        .{ .err = error.NonDeterministicEncoding, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x41, 0x00, 0x05 } }, // bytes after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x80, 0x05 } }, // an array after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0xf9, 0x3c, 0x00, 0x05 } }, // a float after text
        .{ .err = error.UnknownField, .input = &[_]u8{ 0xa2, 0x61, 'a', 0x05, 0x78, 0x1f, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', 'a', 'b', 'c', 'd', 'e', 0x05 } }, // a text longer than every field's name
    };
    for (cases, 0..) |case, number| {
        expectRefusedInChunks(ChunkStrict, .{}, chunk_read, case.err, case.input) catch |err| {
            std.debug.print("key case {d}\n", .{number});
            return err;
        };
    }
}

test "a resumable read checks a list's length against its bounds before it allocates, and a fixed array's against its size" {
    const Caps = struct {
        v: []const u16,
        w: [2]u16,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .v = .{ .min_len = 1, .max_len = 2 } } };
    };
    const valid = [_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x82, 0x01, 0x02 };
    try expectValueInChunks(Caps, .{}, chunk_read, .{ .v = &.{ 1, 2 }, .w = .{ 1, 2 } }, &valid);
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa2, 0x61, 'v', 0x83, 0x01, 0x02, 0x03, 0x61, 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa2, 0x61, 'v', 0x80, 0x61, 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthMismatch, &[_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x83, 0x01, 0x02, 0x03 });
    try expectRefusedInChunks(Caps, .{}, chunk_read, error.LengthMismatch, &[_]u8{ 0xa2, 0x61, 'v', 0x82, 0x01, 0x02, 0x61, 'w', 0x81, 0x01 });
    // Over the bound: refused at the head, with nothing allocated.
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    for (0..12) |cut| {
        const got = chunkedOutcome(Caps, .{}, chunk_read, counting.allocator(), &[_]u8{ 0xa2, 0x61, 'v', 0x83, 0x01, 0x02, 0x03, 0x61, 'w', 0x82, 0x01, 0x02 }, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);

    // The same of a sorted map's entries, and its keys must ascend and be text.
    const ChunkLabeled = struct {
        m: zerde.SortedMap(u8),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 2 } } };
    };
    const entries = [_]zerde.SortedMap(u8).Entry{ .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 } };
    try expectValueInChunks(ChunkLabeled, .{}, chunk_read, .{ .m = .{ .entries = &entries } }, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.DuplicateField, &[_]u8{ 0xa1, 0x61, 'm', 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.UnexpectedType, &[_]u8{ 0xa1, 0x61, 'm', 0xa1, 0x01, 0x01 });
    try expectRefusedInChunks(ChunkLabeled, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x61, 'm', 0xa3, 0x61, 'a', 0x01, 0x61, 'b', 0x02, 0x61, 'c', 0x03 });
    counting = std.testing.FailingAllocator.init(allocator, .{});
    for (0..13) |cut| {
        const got = chunkedOutcome(ChunkLabeled, .{}, chunk_read, counting.allocator(), &[_]u8{ 0xa1, 0x61, 'm', 0xa3, 0x61, 'a', 0x01, 0x61, 'b', 0x02, 0x61, 'c', 0x03 }, &.{cut});
        try std.testing.expectEqual(error.LengthOutOfBounds, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
}

test "a resumable read of a Raw keeps to its bounds, and the containers of one are closed when it ends" {
    const Held = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .min_len = 3, .max_len = 8 } } };
    };
    try expectValueInChunks(Held, .{}, chunk_read, .{ .raw = .{ .bytes = &.{ 0x82, 0x01, 0x02 } } }, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0x01, 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x01 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.LengthOutOfBounds, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x89, 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    // A Raw that is itself deeper than the rest: closing it gives its levels back, or the list after it would be too deep.
    const Both = struct {
        a: zerde.cbor.Raw,
        b: []const []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .max_len = 16 } } };
    };
    const both = [_]u8{ 0xa2, 0x61, 'a', 0x81, 0x81, 0x80, 0x61, 'b', 0x81, 0x81, 0x60 };
    const four: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 4 } };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (0..both.len + 1) |cut| _ = try readInChunks(Both, .{}, four, arena_state.allocator(), &both, &.{cut});
    try expectRefusedInChunks(Both, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_depth = 3 } }, error.CborNestingTooDeep, &both);
}

test "a resumable decoder says when the value is complete, refuses what follows it, and repeats an error" {
    const Scalar = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Decoder = zerde.resumable.Decoder(Scalar, .{}, chunk_read);
    // Input that ends before the value is complete is refused, and stays refused.
    var short = Decoder.init(.{}, arena);
    try std.testing.expect(!(try short.feed(&[_]u8{ 0xa1, 0x61 })));
    try std.testing.expectError(error.UnexpectedEndOfInput, short.finish());
    try std.testing.expectError(error.UnexpectedEndOfInput, short.feed(&[_]u8{ 'n', 0x05 }));
    var decoder = Decoder.init(.{}, arena);
    try std.testing.expect(!(try decoder.feed(&.{})));
    try std.testing.expect(!(try decoder.feed(&[_]u8{ 0xa1, 0x61 })));
    try std.testing.expect(try decoder.feed(&[_]u8{ 'n', 0x05 }));
    // Complete: nothing more is welcome, and nothing is the same.
    try std.testing.expect(try decoder.feed(&.{}));
    try std.testing.expectEqual(@as(u8, 5), (try decoder.finish()).n);
    try std.testing.expectError(error.TrailingCharacters, decoder.feed(&[_]u8{0x00}));
    try std.testing.expectError(error.TrailingCharacters, decoder.feed(&.{}));
    try std.testing.expectError(error.TrailingCharacters, decoder.finish());
    // Trailing bytes in the chunk that completes it.
    var second = Decoder.init(.{}, arena);
    try std.testing.expectError(error.TrailingCharacters, second.feed(&[_]u8{ 0xa1, 0x61, 'n', 0x05, 0x00 }));
    // A refused value is refused again, whatever is fed.
    var third = Decoder.init(.{}, arena);
    try std.testing.expectError(error.UnexpectedType, third.feed(&[_]u8{0x05}));
    try std.testing.expectError(error.UnexpectedType, third.feed(&[_]u8{ 0xa1, 0x61, 'n', 0x05 }));
    try std.testing.expectError(error.UnexpectedType, third.finish());
}

test "a resumable decode charges the strings and the Raw it copies, and its region holds the largest the schema allows" {
    const CopiedRaw = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 1000 } } };
    };
    const CopiedText = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 500 } } };
    };
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 1000 } };
    // The whole-input strict read keeps nothing in the output for either; the resumable one copies them.
    try std.testing.expect(wire.sizes(.{ .whole = zerde.cbor }, CopiedRaw, .{}, read).output < 1000);
    try std.testing.expect(wire.sizes(.resumable, CopiedRaw, .{}, read).output >= 1000);
    try std.testing.expect(wire.sizes(.resumable, CopiedText, .{}, read).output >= 500);
    try std.testing.expectEqual(wire.sizes(.resumable, CopiedText, .{}, read).output, wire.sizes(.resumable, CopiedText, .{}, read).total());

    // A Raw of exactly its bound (an array of 997 zeros, 1000 bytes), in a region of exactly the bound, cut in sevens.
    var raw_item: std.ArrayList(u8) = .empty;
    defer raw_item.deinit(allocator);
    try raw_item.appendSlice(allocator, &.{ 0x99, 0x03, 0xe5 });
    try raw_item.appendNTimes(allocator, 0x00, 997);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w' });
    try input.appendSlice(allocator, raw_item.items);
    const sizes = comptime wire.sizes(.resumable, CopiedRaw, .{}, read);
    var region: Region = .{};
    var decoder: wire.Resumable(CopiedRaw, .{}, read) = .init(region.bytes[0..sizes.output], region.base());
    var at: usize = 0;
    while (at < input.items.len) : (at += 7) _ = try decoder.feed(input.items[at..@min(at + 7, input.items.len)]);
    const decoded = try decoder.finish();
    try std.testing.expectEqualSlices(u8, raw_item.items, try region.memory().bytesOf(decoded.value.raw));
    try std.testing.expect(decoded.used <= sizes.output);
    // One byte more is over the bound of the field.
    try raw_item.appendSlice(allocator, &.{0x00});
    raw_item.items[2] = 0xe6;
    input.items.len = 5;
    try input.appendSlice(allocator, raw_item.items);
    decoder = .init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(input.items));
    // The same for a text, which has no room beyond its bound.
    const text_sizes = comptime wire.sizes(.resumable, CopiedText, .{}, read);
    var text_decoder: wire.Resumable(CopiedText, .{}, read) = .init(region.bytes[0..text_sizes.output], region.base());
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, &.{ 0xa1, 0x61, 's', 0x79, 0x01, 0xf4 });
    try text.appendNTimes(allocator, 'x', 500);
    _ = try text_decoder.feed(text.items);
    try std.testing.expectEqual(@as(usize, 500), (try text_decoder.finish()).value.s.len);
}

test "a resumable read decides absent, null and nested optionals once, at the head of the value, and not again where it goes on" {
    // The first item of the list is a null: a read that looked again after the head would take it for the field's own null.
    const Nulls = struct {
        v: ?[]const ?u8 = null,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .v = .{ .optional = .absent } } };
    };
    try expectChunked(Nulls, .{}, chunk_read, .{ .v = &.{ null, 5, null } });
    try expectChunked(Nulls, .{}, chunk_read, .{});
    // A nested optional field holding a struct: the part of it read before the cut is kept, and not made again.
    const Nested = struct {
        n: ??ChunkInner = null,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try expectChunked(Nested, .{}, chunk_read, .{ .n = @as(?ChunkInner, .{ .a = 1, .b = "xy" }) });
    try expectChunked(Nested, .{}, chunk_read, .{ .n = @as(?ChunkInner, null) });
    try expectChunked(Nested, .{}, chunk_read, .{});
}

test "a resumable read refuses a Raw whose keys repeat or do not ascend, as the whole read does" {
    const Held = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 16 } } };
    };
    try expectRefusedInChunks(Held, .{}, chunk_read, error.DuplicateField, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.UnexpectedTag, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x01 });
    try expectRefusedInChunks(Held, .{}, chunk_read, error.NonDeterministicEncoding, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x18, 0x01 });
}

test "a resumable read counts the items of the whole stream where it reads them, and refuses a claim over the budget before it allocates" {
    // {"a": [1], "b": 2}: six items, which the map's head (four) and the array's (one) do not foresee, so the count is the head of `b`'s value.
    const Budget = struct {
        a: []const u16,
        b: u16,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const mixed = [_]u8{ 0xa2, 0x61, 'a', 0x81, 0x01, 0x61, 'b', 0x02 };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try readInChunks(Budget, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 6 } }, arena_state.allocator(), &mixed, &.{4});
    try expectRefusedInChunks(Budget, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 5 } }, error.TooManyItems, &mixed);
    // A list that claims more items than the budget has left is refused at its head, with nothing allocated for it.
    const Big = struct {
        list: []const u64,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const claim = [_]u8{ 0xa1, 0x64, 'l', 'i', 's', 't', 0x9a, 0x00, 0x0f, 0x42, 0x40 };
    var counting = std.testing.FailingAllocator.init(arena_state.allocator(), .{});
    for (0..claim.len + 1) |cut| {
        const got = chunkedOutcome(Big, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 100 } }, counting.allocator(), &claim, &.{cut});
        try std.testing.expectEqual(error.TooManyItems, got.err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocated_bytes);
}
