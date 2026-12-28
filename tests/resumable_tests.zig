//! Writes in windows, gather, and what a resumable read and write share.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const WireEffect = support.WireEffect;
const WireMsg = support.WireMsg;
const sampleMsg = support.sampleMsg;
const writeInWindows = support.writeInWindows;
const expectWindows = support.expectWindows;
const Resumed = support.Resumed;
const wire = support.wire;
const Region = support.Region;
const RecTree = support.RecTree;

// ---- a typed value written in windows, resumably ---------------------------------------------------------------

test "a typed value written in windows is the bytes of the whole write, in JSON and CBOR, for any window" {
    const msg = sampleMsg();
    try expectWindows(zerde.json, WireMsg, msg, .{}, .{});
    try expectWindows(zerde.cbor, WireMsg, msg, .{}, .{});
    try expectWindows(zerde.cbor, WireMsg, msg, .{}, .{ .deterministic = true });
    // Many unions in a row: a window ends after a payload is complete and before the union's closing tokens.
    const Many = struct { v: []const WireEffect };
    var effects: [24]WireEffect = undefined;
    for (&effects, 0..) |*effect, index| effect.* = if (index % 3 == 0) .noop else if (index % 3 == 1) .{ .delete = .{ .bytes = "gone" } } else .{ .put = .{ .key = .{ .bytes = "k" }, .kind = "x", .revision = index, .meta = "m", .note = null, .level = .low, .ratio = 1, .flag = true } };
    try expectWindows(zerde.json, Many, .{ .v = &effects }, .{}, .{});
    try expectWindows(zerde.cbor, Many, .{ .v = &effects }, .{}, .{ .deterministic = true });
    // A union whose payload ends exactly where the window leaves less room than its closing tokens need: padding moves the
    // end of the payload through every position of a window.
    const Tail = struct { ok: bool };
    const Choice = union(enum) {
        put: Tail,
        gone: zerde.ByteString,
        pub const serde = .{ .bytes = .string };
    };
    const Padded = struct { pad: []const u8, choice: Choice };
    const padding = "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789";
    inline for (.{ zerde.json, zerde.cbor }) |Format| {
        const min = zerde.resumable.Writer(Format, Padded, .{}, .{}).min_window;
        for (0..padding.len) |pad| {
            inline for (.{ 0, 1, 2 }) |extra| {
                const value: Padded = .{ .pad = padding[0..pad], .choice = if (pad % 2 == 0) .{ .put = .{ .ok = true } } else .{ .gone = .{ .bytes = padding[pad..] } } };
                const got = try writeInWindows(Format, Padded, value, .{}, .{}, min + extra);
                defer allocator.free(got);
                var whole: std.Io.Writer.Allocating = .init(allocator);
                defer whole.deinit();
                try zerde.serializeWith(Format, &whole.writer, value, .{}, .{});
                try std.testing.expectEqualSlices(u8, whole.written(), got);
            }
        }
    }
    // Integer keys, an enum as an integer, optional policies, a union of every payload kind.
    try expectWindows(zerde.cbor, WireMsg, .{ .id = .{ 9, 8, 7, 6 }, .effects = &.{}, .grid = &.{}, .pair = .{ 0, 65535 } }, .{}, .{ .deterministic = true });
}

test "a resumable write refuses what the whole write refuses, before the byte it concerns, and needs a window of one token" {
    const bad: Resumed = .{ .text = "a\xff", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "1" }, .numbers = &.{} };
    const Json = zerde.resumable.Writer(zerde.json, Resumed, .{ .bytes = .string }, .{});
    var window: [256]u8 = undefined;
    var resumed = Json.init();
    try std.testing.expectError(error.InvalidUtf8, resumed.fill(bad, &window));
    const bad_raw: Resumed = .{ .text = "a", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "{" }, .numbers = &.{} };
    var again = Json.init();
    try std.testing.expectError(error.UnexpectedToken, again.fill(bad_raw, &window));
    // A window smaller than one token is an error and not an endless loop.
    var small: [Json.min_window - 1]u8 = undefined;
    var tiny = Json.init();
    try std.testing.expectError(error.WindowTooSmall, tiny.fill(.{ .text = "a", .blob = .{ .bytes = "x" }, .raw = .{ .bytes = "1" }, .numbers = &.{} }, &small));
    // The minimum window is the largest token: a field name of the longest key, escaped.
    try std.testing.expect(Json.min_window >= zerde.typed.atomic_room + 6 * "numbers".len);
    const Longer = struct { a_name_that_is_a_good_deal_longer: u8 };
    try std.testing.expect(zerde.resumable.Writer(zerde.json, Longer, .{}, .{}).min_window > Json.min_window);
    // Bad CBOR text, and a Raw that is not deterministic in a deterministic write.
    const BadCbor = struct { s: []const u8, r: zerde.cbor.Raw };
    var cbor_window: [128]u8 = undefined;
    var bad_text = zerde.resumable.Writer(zerde.cbor, BadCbor, .{}, .{}).init();
    try std.testing.expectError(error.InvalidUtf8, bad_text.fill(.{ .s = "\xff", .r = .{ .bytes = &.{0x01} } }, &cbor_window));
    var bad_raw_cbor = zerde.resumable.Writer(zerde.cbor, BadCbor, .{}, .{ .deterministic = true }).init();
    try std.testing.expectError(error.NonDeterministicEncoding, bad_raw_cbor.fill(.{ .s = "a", .r = .{ .bytes = &.{ 0xbf, 0xff } } }, &cbor_window));
}

test "the pieces stop at the edge of a window exactly: a closing quote, a base64 tail, a CBOR head, a 40 digit number" {
    // JSON text that fills the window to its last byte: the closing quote waits for the next window.
    var small: [10]u8 = undefined;
    var w = std.Io.Writer.fixed(&small);
    var state: zerde.typed.TextState = .{};
    try std.testing.expectError(error.WindowFull, zerde.json.writeEscapedPart(&w, "abcdefghi", &state, false));
    try std.testing.expectEqual(@as(usize, 10), w.end);
    var next: [4]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&next);
    try zerde.json.writeEscapedPart(&w2, "abcdefghi", &state, false);
    try std.testing.expectEqualStrings("\"", w2.buffered());
    // A base64 tail of one byte needs four characters, and two are left: it waits.
    var tiny: [3]u8 = undefined;
    var wt = std.Io.Writer.fixed(&tiny);
    var bstate: zerde.typed.TextState = .{};
    try std.testing.expectError(error.WindowFull, zerde.json.writeBytesPart(&wt, .base64, "a", &bstate, false));
    try std.testing.expectEqualStrings("\"", wt.buffered());
    var rest: [8]u8 = undefined;
    var wr = std.Io.Writer.fixed(&rest);
    try zerde.json.writeBytesPart(&wr, .base64, "a", &bstate, false);
    try std.testing.expectEqualStrings("YQ==\"", wr.buffered());
    // A CBOR head of three bytes with two left writes nothing.
    var two: [2]u8 = undefined;
    var wc = std.Io.Writer.fixed(&two);
    var cbor_serializer = zerde.cbor.serializer(&wc, .{});
    var cstate: zerde.typed.TextState = .{};
    const long: [300]u8 = @splat('x');
    try std.testing.expectError(error.WindowFull, cbor_serializer.emitStringPart(&long, &cstate));
    try std.testing.expectEqual(@as(usize, 0), wc.end);
    try std.testing.expect(!cstate.started);
    // The widest numbers, in every window: i128's minimum is 40 characters and the widest f64 is 24.
    const Wide = struct { a: i128, b: f64, c: u128 };
    try expectWindows(zerde.json, Wide, .{ .a = std.math.minInt(i128), .b = -1.7976931348623157e308, .c = std.math.maxInt(u128) }, .{}, .{});
    try expectWindows(zerde.cbor, Wide, .{ .a = std.math.minInt(i64), .b = -1.7976931348623157e308, .c = std.math.maxInt(u64) }, .{}, .{});
}

test "a resumable write keeps 128 open containers, and refuses a deeper value instead of overrunning" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Each level of nesting is two containers: the one-entry map of a union and its array.
    var tree: RecTree = .{ .leaf = 1 };
    var window: [4096]u8 = undefined;
    for (0..70) |level| {
        const children = try arena.allocator().alloc(RecTree, 1);
        children[0] = tree;
        tree = .{ .node = children };
        const Cbor = zerde.resumable.Writer(zerde.cbor, RecTree, .{}, .{ .deterministic = true });
        var resumed = Cbor.init();
        if (level < 63) {
            const filled = try resumed.fill(tree, &window);
            try std.testing.expect(filled.done);
        } else if (level >= 64) {
            try std.testing.expectError(error.ResumeTooDeep, resumed.fill(tree, &window));
        }
    }
}

// ---- gather encode, a skeleton and references -----------------------------------------------------------------------

const GatherFrame = struct {
    id: [4]u8,
    key: zerde.ByteString,
    payload: zerde.ByteString,
    meta: zerde.cbor.Raw,
    note: ?zerde.ByteString = null,
    name: []const u8,
    pub const serde = .{ .fields = .{ .note = .{ .optional = .absent } } };
};

test "a gather encode is the skeleton and references that assemble to the bytes of the whole write" {
    // The bytes the frame holds are in one region that the references are relative to.
    var heap: [4096]u8 align(16) = undefined;
    for (&heap, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const meta = [_]u8{ 0xa1, 0x61, 'k', 0x01 };
    @memcpy(heap[3000..][0..meta.len], &meta);
    const frame: GatherFrame = .{
        .id = .{ 1, 2, 3, 4 },
        .key = .{ .bytes = heap[100..108] },
        .payload = .{ .bytes = heap[1000..2500] },
        .meta = .{ .bytes = heap[3000..][0..meta.len] },
        .note = .{ .bytes = heap[200..204] },
        .name = "frame",
    };
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try zerde.serializeWith(zerde.cbor, &whole.writer, frame, .{}, .{ .deterministic = true });

    var skeleton: [256]u8 = undefined;
    var refs: [8]zerde.gather.Ref = undefined;
    const base = @intFromPtr(&heap);
    const gathered = try zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 1, frame, .{}, .{ .deterministic = true });
    // Four byte strings and the raw item are left out; the array `id` and the text are in the skeleton.
    try std.testing.expectEqual(@as(usize, 4), gathered.refs.len);
    try std.testing.expectEqual(whole.written().len, gathered.len());
    try std.testing.expect(gathered.skeleton.len < 64);
    // The references are in output order, at the offsets of the bytes in the region and of the gaps in the skeleton.
    try std.testing.expectEqual(@as(u32, 100), gathered.refs[0].offset);
    try std.testing.expectEqual(@as(u32, 8), gathered.refs[0].len);
    // In key order: key, meta (the raw item), note, payload.
    try std.testing.expectEqual(@as(u32, 3000), gathered.refs[1].offset);
    try std.testing.expectEqual(@as(u32, 200), gathered.refs[2].offset);
    try std.testing.expectEqual(@as(u32, 1000), gathered.refs[3].offset);
    try std.testing.expectEqual(@as(u32, 1500), gathered.refs[3].len);
    for (gathered.refs[1..], gathered.refs[0 .. gathered.refs.len - 1]) |next, before| try std.testing.expect(next.skeleton_offset >= before.skeleton_offset);
    var out: [2048]u8 = undefined;
    const mem: wire.Memory = .{ .base = base, .regions = &.{&heap} };
    try std.testing.expectEqualSlices(u8, whole.written(), try zerde.gather.assemble(&out, gathered, mem));

    // Only the byte strings of at least min_len are left out: here the payload and nothing else.
    var skeleton_small: [256]u8 = undefined;
    var refs_small: [8]zerde.gather.Ref = undefined;
    const big = try zerde.gather.encode(GatherFrame, &skeleton_small, &refs_small, base, 100, frame, .{}, .{ .deterministic = true });
    try std.testing.expectEqual(@as(usize, 1), big.refs.len);
    try std.testing.expectEqualSlices(u8, whole.written(), try zerde.gather.assemble(&out, big, mem));
    // None at all: the skeleton is the whole frame.
    var skeleton_all: [2048]u8 = undefined;
    const none = try zerde.gather.encode(GatherFrame, &skeleton_all, &refs_small, base, 100_000, frame, .{}, .{ .deterministic = true });
    try std.testing.expectEqual(@as(usize, 0), none.refs.len);
    try std.testing.expectEqualSlices(u8, whole.written(), none.skeleton);
}

test "a gather encode refuses a short skeleton or list, bytes below its base, and a reference outside the memory" {
    var heap: [512]u8 align(16) = @splat(7);
    const frame: GatherFrame = .{ .id = .{ 0, 0, 0, 0 }, .key = .{ .bytes = heap[10..20] }, .payload = .{ .bytes = heap[100..300] }, .meta = .{ .bytes = &.{0xa0} }, .name = "n" };
    var skeleton: [256]u8 = undefined;
    var refs: [8]zerde.gather.Ref = undefined;
    const base = @intFromPtr(&heap);
    // The raw item is a literal outside the heap, so with a floor of one byte it is below `base` or beyond a u32.
    const outside = zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 1, frame, .{}, .{});
    try std.testing.expectError(error.OffsetOutOfRange, outside);
    // With a floor above its length the raw item stays in the skeleton, and the rest is inside the heap.
    const ok = try zerde.gather.encode(GatherFrame, &skeleton, &refs, base, 2, frame, .{}, .{});
    try std.testing.expectEqual(@as(usize, 2), ok.refs.len);
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.encode(GatherFrame, &skeleton, refs[0..1], base, 2, frame, .{}, .{}));
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.encode(GatherFrame, skeleton[0..10], &refs, base, 2, frame, .{}, .{}));
    // The whole frame needs room, and each reference must name memory the caller says it holds.
    var small: [10]u8 = undefined;
    const mem: wire.Memory = .{ .base = base, .regions = &.{&heap} };
    try std.testing.expectError(error.NoSpaceLeft, zerde.gather.assemble(&small, ok, mem));
    var out: [1024]u8 = undefined;
    const elsewhere: wire.Memory = .{ .base = base, .regions = &.{heap[0..50]} };
    try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.assemble(&out, ok, elsewhere));
    // An offset that does not fit 32 bits is refused and not cut: with a base of zero the heap is far above 4 GiB on a 64-bit target.
    if (@sizeOf(usize) > 4) try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.encode(GatherFrame, &skeleton, &refs, 0, 2, frame, .{}, .{}));
    // Bytes below the base are refused as they are written.
    try std.testing.expectError(error.OffsetOutOfRange, zerde.gather.encode(GatherFrame, &skeleton, &refs, base + 100, 2, frame, .{}, .{}));
}

// ---- Resumable reads and writes: names as they are on the wire, and what JSON cannot render ------------------------------------------

const long_variant_name: [200]u8 = @splat('o');

const RenamedUnion = union(enum) {
    maxRetryCount: u8,
    other: u8,
    plainVariantName,
    pub const serde = .{ .rename_all = .snake_case, .fields = .{ .other = .{ .rename = @as([]const u8, &long_variant_name) } } };
};

test "a resumable read and write size their buffers by a union's names on the wire" {
    const T = struct {
        list: []const RenamedUnion,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const value: T = .{ .list = &.{ .{ .maxRetryCount = 3 }, .{ .other = 4 }, .plainVariantName } };
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 64, .max_string_len = 256, .max_input_bytes = 1024 } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, value, .{}, .{ .deterministic = true });
    const input = out.written();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..input.len) |cut| {
        var decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        try std.testing.expectEqualDeep(value, try decoder.finish());
        inline for (.{ wire.Resumable, wire.StreamResumable }, .{ comptime wire.sizes(.resumable, T, .{}, read).output, comptime wire.sizes(.stream, T, .{}, read).output }) |Reading, output| {
            var region: Region = .{};
            var wired: Reading(T, .{}, read) = .init(region.bytes[0..output], region.base());
            _ = try wired.feed(input[0..cut]);
            _ = try wired.feed(input[cut..]);
            const items = (try wired.finish()).value.list;
            try std.testing.expectEqual(@as(u32, 3), items.len);
        }
    }
    // A key as long as the name and not the name, and one longer than every name.
    var decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
    try std.testing.expectError(error.InvalidEnumTag, decoder.feed("\xa1\x64list\x81\xa1\x78\xc8" ++ &@as([200]u8, @splat('X'))));
    decoder = zerde.resumable.Decoder(T, .{}, read).init(.{}, arena);
    try std.testing.expectEqual(false, try decoder.feed("\xa1\x64list\x81\xa1\x78\xc8" ++ &@as([150]u8, @splat('X'))));

    inline for (.{ zerde.cbor, zerde.json }, .{ .{ .deterministic = true }, .{} }) |Format, format_cfg| {
        const Writer = zerde.resumable.Writer(Format, T, .{}, format_cfg);
        var writer = Writer.init();
        var window: [Writer.min_window]u8 = undefined;
        var whole: std.Io.Writer.Allocating = .init(allocator);
        defer whole.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 100) return error.TestUnexpectedResult;
            const filled = try writer.fill(value, &window);
            try whole.writer.writeAll(window[0..filled.len]);
            if (filled.done) break;
        }
        var expected: std.Io.Writer.Allocating = .init(allocator);
        defer expected.deinit();
        try zerde.serializeWith(Format, &expected.writer, value, .{}, format_cfg);
        try std.testing.expectEqualStrings(expected.written(), whole.written());
    }
}

test "a render refuses a simple value that JSON does not have" {
    for ([_][]const u8{ "\xf7", "\xf0", "\xf8\xff", "\x81\xf7", "\xa1\x61a\xe0" }) |stored| {
        var render = zerde.resumable.Render(.{ .bytes = .string }).init();
        var window: [256]u8 = undefined;
        try std.testing.expectError(error.UnexpectedToken, render.fill(stored, &window));
    }
    var render = zerde.resumable.Render(.{ .bytes = .string }).init();
    var window: [256]u8 = undefined;
    const filled = try render.fill("\x83\xf4\xf5\xf6", &window);
    try std.testing.expectEqualStrings("[false,true,null]", window[0..filled.len]);
}

test "a resumable read takes a config of the named type" {
    const read: zerde.cbor.ReadConfig = .{ .mode = .strict };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var decoder = zerde.resumable.Decoder([]const []const u8, .{}, read).init(.{}, arena_state.allocator());
    _ = try decoder.feed("\x81\x62ab");
    try std.testing.expectEqualStrings("ab", (try decoder.finish())[0]);
}

// A type may declare one hook alone, and is walked as usual in the other direction: by the check of the options, and by
// what sizes the windows and the reader's state.

const LongNames = struct {
    an_inner_field_with_a_much_longer_name_than_any_other: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

const DecodeHooked = struct {
    inner: LongNames,
    pub const serde = .{ .deny_unknown_fields = true };
    pub fn zerdeDecode(_: std.mem.Allocator, _: anytype) !DecodeHooked {
        return error.UnexpectedType;
    }
};

const EncodeHooked = struct {
    inner: LongNames,
    pub const serde = .{ .deny_unknown_fields = true };
    pub fn zerdeEncode(_: EncodeHooked, encoder: anytype) !void {
        try encoder.writeNull();
    }
};

test "a type with a decode hook alone is written in windows as usual, and takes an option of a field inside it" {
    const value: DecodeHooked = .{ .inner = .{ .an_inner_field_with_a_much_longer_name_than_any_other = 7 } };
    try expectWindows(zerde.json, DecodeHooked, value, .{}, .{});
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serializeWith(zerde.json, &writer, value, .{ .fields = .{ .an_inner_field_with_a_much_longer_name_than_any_other = .{ .rename = "n" } } }, .{});
    try std.testing.expectEqualStrings("{\"inner\":{\"n\":7}}", writer.buffered());
}

test "a type with an encode hook alone is read in pieces as usual" {
    const input = "\xa1\x65inner\xa1\x78\x35an_inner_field_with_a_much_longer_name_than_any_other\x07";
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const read = try support.readInChunks(EncodeHooked, .{}, strict, arena.allocator(), input, &.{9});
    try std.testing.expectEqual(@as(u8, 7), read.inner.an_inner_field_with_a_much_longer_name_than_any_other);
}

test "a resumable read holds a Raw item to max_string_len, as it holds a string, and a whole read does not" {
    const Held = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // An item of 83 bytes whose strings are each one byte long.
    var input: [86]u8 = undefined;
    input[0..5].* = "\xa1\x61r\x98\x51".*;
    @memset(input[5..], 0x01);
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64 } };
    const whole = try zerde.parseSliceWith(zerde.cbor, Held, allocator, &input, .{}, cfg);
    defer zerde.free(allocator, whole);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    try std.testing.expectError(error.LengthOutOfBounds, support.readInChunks(Held, .{}, cfg, arena.allocator(), &input, &.{9}));
}

const Moved = struct {
    name: []const u8,
    blob: zerde.ByteString,
    fixed: [6]u8,
    item: zerde.cbor.Raw,
    rows: []const struct {
        n: []const u16,
        tag: ?[]const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    },
    labels: zerde.SortedMap([]const u8),
    pick: union(enum) { word: []const u8, none },
    mode: enum { alpha, beta },
    at: zerde.Timestamp,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .item = .{ .max_len = 512 } } };
};

const moved_value: Moved = .{
    .name = "a name that a chunk cuts",
    .blob = .{ .bytes = "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09" },
    .fixed = "abcdef".*,
    // Long enough that the copy of it grows more than once.
    .item = .{ .bytes = "\x98\x3c" ++ @as([40]u8, @splat(0x01)) ++ @as([40]u8, @bitCast(@as([20][2]u8, @splat("\x61x".*)))) },
    .rows = &.{ .{ .n = &.{ 1, 500, 3 }, .tag = "t" }, .{ .n = &.{}, .tag = null } },
    .labels = .{ .entries = &.{ .{ .key = "a", .value = "first" }, .{ .key = "bb", .value = "second" } } },
    .pick = .{ .word = "chosen" },
    .mode = .beta,
    .at = .{ .nanoseconds = 1_700_000_000_123_456_789 },
};

/// Feeds `frame` to `decoder` in pieces of `step` bytes, and moves it to another address before each, leaving no byte of it
/// where it was.
fn feedMoving(slots: anytype, args: anytype, frame: []const u8, step: usize) !*@TypeOf(slots[0]) {
    var at: usize = 0;
    var current: usize = 0;
    while (at < frame.len) : (at += step) {
        const next = 1 - current;
        @memcpy(std.mem.asBytes(&slots[next]), std.mem.asBytes(&slots[current]));
        @memset(std.mem.asBytes(&slots[current]), 0xaa);
        current = next;
        const piece = frame[at..@min(at + step, frame.len)];
        _ = try @call(.auto, @TypeOf(slots[0]).feed, .{&slots[current]} ++ args ++ .{piece});
    }
    return &slots[current];
}

test "a decoder that moves in memory between two calls reads what one that stays reads" {
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 512, .max_items = 256 } };
    const frame = try support.deterministicBytes(Moved, .{}, moved_value);
    defer allocator.free(frame);
    for ([_]usize{ 1, 3, 7, 64 }) |step| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const Decoder = zerde.resumable.Decoder(Moved, .{}, read);
        var decoders: [2]Decoder = undefined;
        decoders[0] = .init(.{}, arena.allocator());
        const decoder = try feedMoving(&decoders, .{}, frame, step);
        try std.testing.expectEqualDeep(moved_value, try decoder.finish());

        const Reading = zerde.resumable.Reading(zerde.typed.TypedSink, Moved, .{}, read, .copied);
        var readings: [2]Reading = undefined;
        readings[0] = .init();
        const reading = try feedMoving(&readings, .{ zerde.typed.TypedSink{}, arena.allocator() }, frame, step);
        try std.testing.expectEqualDeep(moved_value, try reading.finish());

        inline for (.{ wire.Resumable, wire.StreamResumable }) |Read| {
            const Wired = Read(Moved, .{}, read);
            var outputs: [2][4096]u8 align(16) = undefined;
            var wired: [2]Wired = undefined;
            wired[0] = .init(&outputs[0], @intFromPtr(&outputs[0]));
            const moved = try (try feedMoving(&wired, .{}, frame, step)).finish();
            var still: Wired = .init(&outputs[1], @intFromPtr(&outputs[1]));
            try std.testing.expect(try still.feed(frame));
            const stayed = try still.finish();
            try std.testing.expectEqual(stayed.used, moved.used);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&stayed.value), std.mem.asBytes(&moved.value));
            try std.testing.expectEqualSlices(u8, outputs[1][0..stayed.used], outputs[0][0..moved.used]);
            if (Read == wire.Resumable) {
                const memory: wire.Memory = .{ .base = @intFromPtr(&outputs[0]), .regions = &.{&outputs[0]} };
                try std.testing.expectEqualDeep(moved_value, try wire.fromWire(Moved, null, arena.allocator(), memory, moved.value));
            }
        }
    }
}

test "a resumable write has room at the end of a window for an integer of any width" {
    // Wider than every name and key of the types below, so that the integer alone sets their smallest window.
    const Big = enum(u512) {
        top = std.math.maxInt(u512),
        _,
        pub const serde = .{ .enum_repr = .integer };
    };
    const Bits = packed struct(u512) { all: u512 };
    const Wide = struct { u: u256, i: i256, list: []const u256, e: Big, p: Bits, o: ?u256 };
    const top = std.math.maxInt(u256);
    const value: Wide = .{ .u = top, .i = std.math.minInt(i256), .list = &.{ top, top, top }, .e = .top, .p = .{ .all = std.math.maxInt(u512) }, .o = top };
    try expectWindows(zerde.json, Wide, value, .{}, .{});
    // An integer that is longer than every other token sets the smallest window.
    try expectWindows(zerde.json, u512, std.math.maxInt(u512), .{}, .{});
    try expectWindows(zerde.json, []const Big, &.{ .top, .top }, .{}, .{});
    try expectWindows(zerde.json, struct { a: Bits }, .{ .a = .{ .all = std.math.maxInt(u512) } }, .{}, .{});
}
