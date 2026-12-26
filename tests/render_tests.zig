//! Stored CBOR rendered as JSON in windows.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const deterministicBytes = support.deterministicBytes;
const expectJsonError = support.expectJsonError;
const nestedCbor = support.nestedCbor;
const wire = support.wire;
const Region = support.Region;
const long_key = support.long_key;

// ---- stored CBOR rendered as JSON in windows --------------------------------------------------------------------

/// The JSON of the stored CBOR `stored` by reading it (strict) into the value writer: the whole-buffer render.
fn renderWhole(stored: []const u8, comptime json_cfg: anytype) ![]u8 {
    var reader = try zerde.cbor.pullReader(allocator, stored, .{ .mode = zerde.cbor.Mode.strict });
    defer reader.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var writer = zerde.json.valueWriter(allocator, &out.writer, json_cfg);
    defer writer.deinit();
    while (try reader.next()) |event| try writer.writeEvent(event);
    try writer.finish();
    try reader.finish();
    return out.toOwnedSlice();
}

/// Every window of the resumable render, joined.
fn renderInWindows(comptime json_cfg: anytype, stored: []const u8, window_len: usize) ![]u8 {
    var render = zerde.resumable.Render(json_cfg).init();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    while (true) {
        const filled = try render.fill(stored, window);
        try std.testing.expect(filled.len <= window_len);
        try out.appendSlice(allocator, window[0..filled.len]);
        if (filled.done) break;
        try std.testing.expect(filled.len > 0);
    }
    try std.testing.expectEqual(@as(usize, 0), (try render.fill(stored, window)).len);
    return out.toOwnedSlice(allocator);
}

/// The render in windows is the whole render, for every window from the smallest to a few hundred bytes more and one that holds it all.
fn expectRenderWindows(comptime json_cfg: anytype, stored: []const u8) !void {
    const whole = try renderWhole(stored, json_cfg);
    defer allocator.free(whole);
    const min = zerde.resumable.Render(json_cfg).min_window;
    var size: usize = min;
    while (size < min + 300) : (size += 1) {
        const got = try renderInWindows(json_cfg, stored, size);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(whole, got);
    }
    const all = try renderInWindows(json_cfg, stored, whole.len + min);
    defer allocator.free(all);
    try std.testing.expectEqualStrings(whole, all);
}

const render_text: []const u8 = "text with \"quotes\", a \\ and a tab\t, a newline\n, a control \x01, \xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80, and so on and on";

const render_bytes_data: [500]u8 = blk: {
    var data: [500]u8 = undefined;
    for (&data, 0..) |*byte, index| byte.* = @truncate(index * 7);
    break :blk data;
};

const render_labels = [_]zerde.SortedMap(u32).Entry{
    .{ .key = "b", .value = 2 },
    .{ .key = "cc", .value = 4_000_000_000 },
    .{ .key = "d\"d", .value = 0 },
    .{ .key = "\xc3\xa9\xe2\x82\xac", .value = 1 },
    .{ .key = long_key, .value = 9 },
};

const render_rows = [_][]const u16{ &.{ 1, 2, 3 }, &.{}, &.{65535} };

const RenderInner = struct {
    flag: bool,
    note: ?[]const u8,
    pub const serde = .{ .fields = .{ .note = .{ .optional = .nullable } } };
};

const RenderDoc = struct {
    nothing: ?u8,
    yes: bool,
    no: bool,
    big: u64,
    neg: i64,
    half: f64,
    single: f64,
    double: f64,
    huge: f64,
    tiny: f64,
    zero: f64,
    negative_zero: f64,
    text: []const u8,
    long_text: []const u8,
    blob: zerde.ByteString,
    rows: []const []const u16,
    labels: zerde.SortedMap(u32),
    empty_labels: zerde.SortedMap(u8),
    inner: RenderInner,
    pub const serde = .{ .fields = .{ .nothing = .{ .optional = .nullable } } };
};

fn sampleRenderDoc(blob: []const u8) RenderDoc {
    return .{
        .nothing = null,
        .yes = true,
        .no = false,
        .big = std.math.maxInt(u64),
        .neg = std.math.minInt(i64),
        .half = 1.5,
        .single = 100000.0,
        .double = 0.1,
        .huge = 1e300,
        .tiny = 5e-324,
        .zero = 0.0,
        .negative_zero = -0.0,
        .text = render_text,
        .long_text = long_key,
        .blob = .{ .bytes = blob },
        .rows = &render_rows,
        .labels = .{ .entries = &render_labels },
        .empty_labels = .{ .entries = &.{} },
        .inner = .{ .flag = true, .note = null },
    };
}

test "stored CBOR is rendered as JSON in windows as it is rendered whole, for every window" {
    // `.string` writes bytes as JSON strings, so they must be text; base64 takes any.
    var stored = try writeCbor(sampleRenderDoc(long_key), .{}, .{ .deterministic = true });
    defer stored.deinit();
    try expectRenderWindows(.{ .bytes = .string }, stored.written());
    var binary = try writeCbor(sampleRenderDoc(&render_bytes_data), .{}, .{ .deterministic = true });
    defer binary.deinit();
    try expectRenderWindows(.{ .bytes = zerde.BytesEncoding.base64 }, binary.written());
    try expectRenderWindows(.{ .bytes = zerde.BytesEncoding.base64url, .trusted_text = true }, binary.written());
    try std.testing.expectError(error.InvalidUtf8, renderWhole(binary.written(), .{ .bytes = .string }));
    var render = zerde.resumable.Render(.{ .bytes = .string }).init();
    var window: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidUtf8, render.fill(binary.written(), &window));
    try expectRenderWindows(.{ .bytes = zerde.BytesEncoding.base64url, .trusted_text = true }, stored.written());
    // The pieces of a document: a scalar, an empty container, nested empty ones, a string longer than the window.
    inline for (.{
        &[_]u8{0x05},
        &[_]u8{0x20},
        &[_]u8{0xf5},
        &[_]u8{0xf6},
        &[_]u8{ 0xf9, 0x3c, 0x00 },
        &[_]u8{0x80},
        &[_]u8{0xa0},
        &[_]u8{ 0x82, 0x80, 0xa0 },
        &[_]u8{ 0xa1, 0x60, 0xa1, 0x61, 'k', 0x80 },
        &[_]u8{0x60},
        &[_]u8{0x40},
        &[_]u8{ 0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        &[_]u8{ 0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
    }) |item| try expectRenderWindows(.{ .bytes = .string }, item);
    // Containers 128 deep, which is as deep as there is room for.
    const deep = try nestedCbor(127, 0x81);
    defer allocator.free(deep);
    try expectRenderWindows(.{ .bytes = .string }, deep);
}

test "the first window of a render refuses what cannot be rendered, with the error of the whole render, and writes nothing" {
    const Case = struct { err: anyerror, stored: []const u8 };
    const deep = try nestedCbor(128, 0x81);
    defer allocator.free(deep);
    // Faults after more than a window: the first window must already refuse them.
    var late_nan: std.ArrayList(u8) = .empty;
    defer late_nan.deinit(allocator);
    try late_nan.appendSlice(allocator, &.{ 0x82, 0x79, 0x01, 0x2c });
    try late_nan.appendNTimes(allocator, 'k', 300);
    try late_nan.appendSlice(allocator, &.{ 0xf9, 0x7e, 0x00 });
    var late_key: std.ArrayList(u8) = .empty;
    defer late_key.deinit(allocator);
    try late_key.appendSlice(allocator, &.{ 0x82, 0x79, 0x01, 0x2c });
    try late_key.appendNTimes(allocator, 'k', 300);
    try late_key.appendSlice(allocator, &.{ 0xa1, 0x01, 0x01 });
    const cases = [_]Case{
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa1, 0x01, 0x01 } }, // an integer key
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa1, 0x41, 'k', 0x01 } }, // a byte string key
        .{ .err = error.UnexpectedType, .stored = &.{ 0xa2, 0x61, 'a', 0x01, 0xf5, 0x01 } }, // a bool key, after a good entry
        .{ .err = error.NonFiniteFloat, .stored = &.{ 0xf9, 0x7e, 0x00 } },
        .{ .err = error.NonFiniteFloat, .stored = &.{ 0x82, 0x01, 0xf9, 0x7c, 0x00 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0xa2, 0x61, 'b', 0x01, 0x61, 'a', 0x02 } },
        .{ .err = error.DuplicateField, .stored = &.{ 0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0x18, 0x05 } },
        .{ .err = error.NonDeterministicEncoding, .stored = &.{ 0x9f, 0xff } },
        .{ .err = error.UnexpectedTag, .stored = &.{ 0xc1, 0x01 } },
        .{ .err = error.InvalidUtf8, .stored = &.{ 0x62, 0xff, 0xff } },
        .{ .err = error.UnexpectedEndOfInput, .stored = &.{ 0x82, 0x01 } },
        .{ .err = error.TrailingCharacters, .stored = &.{ 0x01, 0x02 } },
        .{ .err = error.CborNestingTooDeep, .stored = deep },
        .{ .err = error.NonFiniteFloat, .stored = late_nan.items },
        .{ .err = error.UnexpectedType, .stored = late_key.items },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("render case {d}\n", .{number});
        try std.testing.expectError(case.err, renderWhole(case.stored, .{ .bytes = .string }));
        var render = zerde.resumable.Render(.{ .bytes = .string }).init();
        var window: [128]u8 = undefined;
        try std.testing.expectError(case.err, render.fill(case.stored, &window));
    }
    // A window smaller than one token is refused, and the item is not touched.
    var render = zerde.resumable.Render(.{ .bytes = .string }).init();
    var small: [zerde.resumable.Render(.{ .bytes = .string }).min_window - 1]u8 = undefined;
    try std.testing.expectError(error.WindowTooSmall, render.fill(&.{0x05}, &small));
}

const StreamItem = struct {
    label: []const u8,
    data: zerde.ByteString,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .label = .{ .max_len = 16 }, .data = .{ .max_len = 6000 } } };
};

const StreamMsg = struct {
    id: u32,
    name: []const u8,
    blob: zerde.ByteString,
    items: []const StreamItem,
    raw: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{
        .name = .{ .max_len = 3000 },
        .blob = .{ .max_len = 6000 },
        .items = .{ .max_len = 4 },
        .raw = .{ .max_len = 40 },
    } };
};

const stream_read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 6000, .max_items = 100, .max_input_bytes = 20000 } };

/// The decode of `input` that is cut at `cuts` in a region of exactly `streamRegionSizes`: every text and byte string is a span of
/// `input` itself (its position in the stream), and the arrays, the `Raw` and the sorted map's keys are spans of the region.
fn expectStreamSpans(input: []const u8, expected: StreamMsg, cuts: []const usize) !void {
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    var region: Region = .{};
    var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    var from: usize = 0;
    for (cuts) |cut| {
        _ = try decoder.feed(input[from..cut]);
        from = cut;
    }
    _ = try decoder.feed(input[from..]);
    const decoded = try decoder.finish();
    try std.testing.expect(decoded.used <= sizes.output);
    const stream: wire.Memory = .{ .base = @intFromPtr(input.ptr), .regions = &.{input} };
    const memory = region.memory();
    const value = decoded.value;
    try std.testing.expectEqual(expected.id, value.id);
    try std.testing.expectEqualSlices(u8, expected.name, try stream.bytesOf(value.name));
    try std.testing.expectEqualSlices(u8, expected.blob.bytes, try stream.bytesOf(value.blob));
    const items = try memory.listOf(wire.Wire(StreamItem), value.items);
    try std.testing.expectEqual(expected.items.len, items.len);
    for (expected.items, items) |want, got| {
        try std.testing.expectEqualSlices(u8, want.label, try stream.bytesOf(got.label));
        try std.testing.expectEqualSlices(u8, want.data.bytes, try stream.bytesOf(got.data));
    }
    try std.testing.expectEqualSlices(u8, expected.raw.bytes, try memory.bytesOf(value.raw));
}

test "a resumable decode that leaves strings in the stream gives their positions, at every cut, in a region that holds none of them" {
    // Text that is not ASCII, so a cut falls inside a character; a byte string longer than the whole region.
    var name: [200]u8 = undefined;
    for (0..100) |at| {
        name[at * 2] = 0xc3;
        name[at * 2 + 1] = 0xa9;
    }
    var blob: [5000]u8 = undefined;
    for (&blob, 0..) |*byte, at| byte.* = @truncate(at *% 7);
    const items = [_]StreamItem{
        .{ .label = "", .data = .{ .bytes = "" } },
        .{ .label = "sécond", .data = .{ .bytes = &blob } },
        .{ .label = "third", .data = .{ .bytes = "xyz" } },
    };
    const raw = [_]u8{ 0x83, 0x01, 0x02, 0x03 };
    const expected: StreamMsg = .{ .id = 70000, .name = &name, .blob = .{ .bytes = &blob }, .items = &items, .raw = .{ .bytes = &raw } };
    const input = try deterministicBytes(StreamMsg, .{}, expected);
    defer allocator.free(input);

    // The region is a fraction of the input, and holds no string: the arrays, the keys and the Raw only.
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    try std.testing.expect(sizes.output < 1200);
    try std.testing.expect(sizes.output * 4 < input.len);
    try std.testing.expect(wire.resumableRegionSizes(StreamMsg, .{}, stream_read).output > blob.len + name.len);
    try std.testing.expectEqual(sizes.output, wire.maxStreamArenaSize(StreamMsg, .{}, stream_read));

    try expectStreamSpans(input, expected, &.{});
    for (0..input.len + 1) |cut| try expectStreamSpans(input, expected, &.{cut});
    var step: usize = 1;
    while (step < 70) : (step = step * 3 + 1) {
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(allocator);
        var at: usize = step;
        while (at < input.len) : (at += step) try cuts.append(allocator, at);
        try expectStreamSpans(input, expected, cuts.items);
    }
}

test "a resumable decode that leaves strings in the stream refuses what the whole read refuses, and a position past 4 GiB" {
    const input_ok = try deterministicBytes(StreamMsg, .{}, .{ .id = 1, .name = "ok", .blob = .{ .bytes = "b" }, .items = &.{}, .raw = .{ .bytes = &.{0x01} } });
    defer allocator.free(input_ok);
    const sizes = comptime wire.streamRegionSizes(StreamMsg, .{}, stream_read);
    var region: Region = .{};
    // Invalid UTF-8 in the name, cut at every offset: refused once the character is whole.
    const bad = try allocator.dupe(u8, input_ok);
    defer allocator.free(bad);
    const name_at = std.mem.indexOf(u8, bad, "ok").?;
    // A character the text ends in the middle of is refused too, at the end of the text.
    for ([_][2]u8{ .{ 0xc3, 0x28 }, .{ 'o', 0xc3 } }) |pair| {
        bad[name_at] = pair[0];
        bad[name_at + 1] = pair[1];
        for (0..bad.len + 1) |cut| {
            var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
            decoder.init(region.bytes[0..sizes.output], region.base());
            const first = decoder.feed(bad[0..cut]);
            if (first) |_| {
                try std.testing.expectError(error.InvalidUtf8, decoder.feed(bad[cut..]));
            } else |err| try std.testing.expectEqual(error.InvalidUtf8, err);
        }
    }
    // A text over its bound is refused from its head, before any of it is read.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    try long.appendSlice(allocator, &.{ 0xa6, 0x62, 'i', 'd', 0x01, 0x63, 'r', 'a', 'w', 0x01, 0x64, 'b', 'l', 'o', 'b', 0x40, 0x64, 'n', 'a', 'm', 'e', 0x79, 0x0b, 0xb9 });
    var decoder: wire.StreamResumable(StreamMsg, .{}, stream_read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(long.items));
    // The span of a string whose position does not fit 32 bits.
    var sink: wire.WireSink = undefined;
    try std.testing.expectError(error.OffsetOutOfRange, sink.span([]const u8, 0xffff_fff0, 0x20));
    try std.testing.expectEqual(wire.Span{ .offset = 0xffff_fff0, .len = 0x0f }, try sink.span([]const u8, 0xffff_fff0, 0x0f));
    try std.testing.expectEqual(wire.Span{ .offset = 0, .len = 0 }, try sink.span([]const u8, 123, 0));
}

const StreamKeyed = struct {
    name: []const u8,
    labels: zerde.SortedMap(zerde.ByteString),
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 40 }, .labels = .{ .max_len = 3, .elem = .{ .max_len = 40 } } } };
};

test "a resumable decode that leaves strings in the stream keeps a sorted map's keys, and they are compared, at every cut" {
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_items = 50, .max_input_bytes = 1000 } };
    const Entry = zerde.SortedMap(zerde.ByteString).Entry;
    const entries = [_]Entry{ .{ .key = "a", .value = .{ .bytes = "one" } }, .{ .key = "bb", .value = .{ .bytes = "two" } }, .{ .key = "ccc", .value = .{ .bytes = "" } } };
    const expected: StreamKeyed = .{ .name = "named", .labels = .{ .entries = &entries } };
    const input = try deterministicBytes(StreamKeyed, .{}, expected);
    defer allocator.free(input);
    const sizes = comptime wire.streamRegionSizes(StreamKeyed, .{}, read);
    // Three keys of up to 64 bytes are charged, and the value strings and the name are not.
    try std.testing.expect(sizes.output >= 3 * 64 + 256);
    try std.testing.expect(wire.resumableRegionSizes(StreamKeyed, .{}, read).output >= sizes.output + 40 + 3 * 40);
    const stream: wire.Memory = .{ .base = @intFromPtr(input.ptr), .regions = &.{input} };
    var region: Region = .{};
    for (0..input.len + 1) |cut| {
        var decoder: wire.StreamResumable(StreamKeyed, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        _ = try decoder.feed(input[0..cut]);
        _ = try decoder.feed(input[cut..]);
        const decoded = try decoder.finish();
        try std.testing.expectEqualSlices(u8, "named", try stream.bytesOf(decoded.value.name));
        const got = try region.memory().listOf(wire.Wire(Entry), decoded.value.labels.entries);
        try std.testing.expectEqual(@as(usize, 3), got.len);
        for (entries, got) |want, have| {
            try std.testing.expectEqualSlices(u8, want.key, try region.memory().bytesOf(have.key));
            try std.testing.expectEqualSlices(u8, want.value.bytes, try stream.bytesOf(have.value));
        }
    }
}

test "a resumable decode holds a Raw that fills the input in a region of exactly its bound, fed a byte at a time" {
    const BigRaw = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 20000 } } };
    };
    // The Raw's own bound and the string bound are far above what the input allows, which is what clamps the charge.
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 20000, .max_input_bytes = 6000 } };
    const sizes = comptime wire.resumableRegionSizes(BigRaw, .{}, read);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x59, 0x17, 0x60 });
    try input.appendNTimes(allocator, 0xff, 5984);
    try std.testing.expect(input.items.len <= 6000);
    var region: Region = .{};
    var decoder: wire.Resumable(BigRaw, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    for (input.items) |byte| _ = try decoder.feed(&.{byte});
    const decoded = try decoder.finish();
    try std.testing.expectEqualSlices(u8, input.items[5..], try region.memory().bytesOf(decoded.value.raw));
    try std.testing.expect(decoded.used <= sizes.output);
    // The bytes it grows through are never more than the stream may still hold, wherever the item starts.
    try std.testing.expect(sizes.output <= 6000 + 256);
}

test "a fixed array read from an array of unstated length takes exactly its length, and frees what it read when it does not" {
    // JSON states no length: too few items is refused at the end, too many at the first one past it.
    try expectJsonError([3]u16, error.LengthMismatch, "[]");
    try expectJsonError([3]u16, error.LengthMismatch, "[1,2]");
    try expectJsonError([3]u16, error.LengthMismatch, "[1,2,3,4]");
    try std.testing.expectEqual([3]u16{ 1, 2, 3 }, try zerde.json.parseSlice([3]u16, allocator, "[1,2,3]"));
    // Owning elements read before the short end are freed (the testing allocator reports a leak).
    try expectJsonError([3][]const u8, error.LengthMismatch, "[\"a\",\"b\"]");
}

test "a resumable decode that leaves strings in the stream holds a text to its least length too, at every cut" {
    const Short = struct {
        name: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .min_len = 2, .max_len = 10 } } };
    };
    const read = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_input_bytes = 100 } };
    const sizes = comptime wire.streamRegionSizes(Short, .{}, read);
    var region: Region = .{};
    const too_short = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x61, 'x' };
    const enough = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x62, 'x', 'y' };
    for (0..too_short.len + 1) |cut| {
        var decoder: wire.StreamResumable(Short, .{}, read) = undefined;
        decoder.init(region.bytes[0..sizes.output], region.base());
        const first = decoder.feed(too_short[0..cut]);
        if (first) |_| {
            try std.testing.expectError(error.LengthOutOfBounds, decoder.feed(too_short[cut..]));
        } else |err| try std.testing.expectEqual(error.LengthOutOfBounds, err);
    }
    var decoder: wire.StreamResumable(Short, .{}, read) = undefined;
    decoder.init(region.bytes[0..sizes.output], region.base());
    _ = try decoder.feed(&enough);
    try std.testing.expectEqual(wire.Span{ .offset = 7, .len = 2 }, (try decoder.finish()).value.name);
}
