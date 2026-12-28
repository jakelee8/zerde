//! The size that a wire read needs, against the worst input.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const WireRecord = support.WireRecord;
const wire = support.wire;
const Region = support.Region;
const decodeWithin = support.decodeWithin;
const decodeWithinAs = support.decodeWithinAs;
const rebuildPeak = support.rebuildPeak;
const hungry = support.hungry;

// ---- the arena bound against adversarial input; bools; limits while a JSON string is read --------------------------

test "a JSON string over its max_len is LengthOutOfBounds, not an arena that ran out" {
    const Capped = struct {
        t: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .t = .{ .max_len = 4 } } };
    };
    const cfg = .{ .limits = .{ .max_string_len = 4096, .max_items = 16 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Capped, .{}, cfg);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"t\":\"");
    for (0..3000) |_| try input.appendSlice(allocator, "\\n");
    try input.appendSlice(allocator, "\"}");
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.json, Capped, bound, input.items, cfg));
    // The typed read says the same without an arena of any size.
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(Capped, allocator, input.items));
    // Within the bound, escaped, it reads.
    _ = try decodeWithin(zerde.json, Capped, bound, "{\"t\":\"\\n\\n\\n\\n\"}", cfg);
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.json, Capped, bound, "{\"t\":\"\\n\\n\\n\\n\\n\"}", cfg));
    // A field with no max_len keeps the config's limit and its error.
    const Free = struct { t: []const u8 };
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceWith(Free, allocator, input.items, .{}, .{ .limits = .{ .max_string_len = 100 } }));
    // Bytes in base64: the bound is on the decoded bytes, and the token is a third longer.
    const BlobBound = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 6 } } };
    };
    const six = try zerde.json.parseSliceWith(BlobBound, allocator, "{\"b\":\"AAECAwQF\"}", .{ .bytes = .base64 }, .{});
    defer zerde.free(allocator, six);
    try std.testing.expectEqual(@as(usize, 6), six.b.bytes.len);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(BlobBound, allocator, "{\"b\":\"AAECAwQFBg==\"}", .{ .bytes = .base64 }, .{}));
    var long_blob: std.ArrayList(u8) = .empty;
    defer long_blob.deinit(allocator);
    try long_blob.appendSlice(allocator, "{\"b\":\"");
    for (0..2000) |_| try long_blob.appendSlice(allocator, "AAAA");
    try long_blob.appendSlice(allocator, "\"}");
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(BlobBound, allocator, long_blob.items, .{ .bytes = .base64 }, .{}));
}

test "nested lists share the max_items budget, and the bound holds for the input that spends it all" {
    const Nested = struct {
        grid: []const []const u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .limits = .{ .max_items = 256, .max_string_len = 64 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Nested, .{}, cfg);
    // One budget, not one per level: well under the per-level product (256 * (3 * 256 + 32) * 4 = 800 KB).
    try std.testing.expect(bound.total() < 40_000);
    try std.testing.expect(bound.total() > 8_000);
    // Worst shapes: every item a list of one, one list of all the items, and in between.
    inline for (.{ 1, 3, 20, 120 }) |per_list| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, "{\"grid\":[");
        // Each list is one item and so is each number: 256 items in the whole input, counting the object and its key.
        var items: usize = 3;
        var first = true;
        while (items + 1 + per_list <= 256) : (items += 1 + per_list) {
            if (!first) try input.append(allocator, ',');
            first = false;
            try input.append(allocator, '[');
            for (0..per_list) |k| {
                if (k != 0) try input.append(allocator, ',');
                try input.append(allocator, '7');
            }
            try input.append(allocator, ']');
        }
        try input.appendSlice(allocator, "]}");
        const used = try decodeWithin(zerde.json, Nested, bound, input.items, cfg);
        try std.testing.expect(used <= bound.output);
    }
    // One more item than the budget is refused by the reader, not by the arena.
    var over: std.ArrayList(u8) = .empty;
    defer over.deinit(allocator);
    try over.appendSlice(allocator, "{\"grid\":[[");
    for (0..260) |k| {
        if (k != 0) try over.append(allocator, ',');
        try over.append(allocator, '1');
    }
    try over.appendSlice(allocator, "]]}");
    try std.testing.expectError(error.TooManyItems, decodeWithin(zerde.json, Nested, bound, over.items, cfg));
    // A field with its own max_len is charged in full per element, and still bounded.
    const Own = struct {
        rows: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 3, .elem = .{ .max_len = 5 } } } };
    };
    const own_bound = comptime wire.sizes(.{ .whole = zerde.json }, Own, .{}, .{ .limits = .{ .max_string_len = 64, .max_items = 64 } });
    _ = try decodeWithin(zerde.json, Own, own_bound, "{\"rows\":[\"\\n\\n\\n\\n\\n\",\"\\t\\t\\t\\t\\t\",\"\\r\\r\\r\\r\\r\"]}", .{ .limits = .{ .max_string_len = 64, .max_items = 64 } });
}

test "the bound holds for a raw item built to cost the reader most" {
    const Held = struct {
        meta: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .meta = .{ .max_len = 600 } } };
    };
    const cfg = .{ .limits = .{ .max_depth = 16, .max_items = 100_000, .max_string_len = 600 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Held, .{}, cfg);
    // A map whose key is a map whose key is a map: each level is a key holding the one inside it, and
    // so is recorded in canonical form again at every level. `a1 <key> 00` is four bytes more per level.
    var item: std.ArrayList(u8) = .empty;
    defer item.deinit(allocator);
    const levels = 14;
    for (0..levels) |_| try item.appendSlice(allocator, &.{0xa1});
    try item.appendSlice(allocator, &.{ 0x61, 'k' });
    for (0..levels) |_| try item.appendSlice(allocator, &.{0x00});
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a' });
    try input.appendSlice(allocator, item.items);
    const used = try decodeWithin(zerde.cbor, Held, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // Many small maps in one item: the records, not the key bytes.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(allocator);
    try wide.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a', 0x99, 0x00, 0x60 });
    for (0..96) |_| try wide.appendSlice(allocator, &.{ 0xa1, 0x00, 0x00 });
    // 96 maps of one entry in an array of 96: 0x99 0x00 0x60 is 96 items.
    const used_wide = try decodeWithin(zerde.cbor, Held, bound, wide.items, cfg);
    try std.testing.expect(used_wide <= bound.output);
    // Over the field's max_len is refused by the field, before the reader records anything.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x64, 'm', 'e', 't', 'a', 0x99, 0x01, 0xf4 });
    for (0..500) |_| try big.appendSlice(allocator, &.{ 0xa1, 0x00, 0x00 });
    try std.testing.expectError(error.LengthOutOfBounds, decodeWithin(zerde.cbor, Held, bound, big.items, cfg));
}

test "a union is charged at its worst variant, and a variant that fails halfway leaves the arena as it was" {
    const Light = struct {
        n: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const HeavyBound = struct {
        rows: []const WireRecord,
        text: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 2 }, .text = .{ .max_len = 8 } } };
    };
    const Choice = union(enum) {
        heavy: HeavyBound,
        light: Light,
        plain,
    };
    const Picks = struct {
        picks: []const Choice,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .picks = .{ .max_len = 3 } } };
    };
    const cfg = .{ .limits = .{ .max_string_len = 64, .max_items = 256 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Picks, .{}, cfg);
    // The heaviest variant, three times, with every string escaped.
    const record = "{\"key\":\"\\n\\n\",\"kind\":\"\\t\\t\",\"revision\":1,\"meta\":\"\\r\",\"level\":7,\"ratio\":1.5,\"flag\":true}";
    const heavy = "{\"heavy\":{\"rows\":[" ++ record ++ "," ++ record ++ "],\"text\":\"\\n\\n\\n\\n\\n\\n\\n\\n\"}}";
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"picks\":[" ++ heavy ++ "," ++ heavy ++ "," ++ heavy ++ "]}");
    const used = try decodeWithin(zerde.json, Picks, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // A variant that fails after it allocated: the next decode in the same arena starts where this one did.
    var region: Region = .{};
    const bad = "{\"picks\":[" ++ heavy ++ ",{\"heavy\":{\"rows\":[],\"text\":\"toolongtext\"}}]}";
    @memcpy(region.bytes[0..bad.len], bad);
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[bad.len..][0..bound.total()]);
    try std.testing.expectError(error.LengthOutOfBounds, support.decodeArena(zerde.json, Picks, &arena, region.base(), region.bytes[0..bad.len], .{}, cfg));
    try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    // Two variants in one object, a variant named twice, and an unknown variant: errors, with the same restore.
    inline for (.{ "{\"picks\":[{\"light\":{\"n\":1},\"plain\":null}]}", "{\"picks\":[{\"light\":{\"n\":1},\"light\":{\"n\":2}}]}", "{\"picks\":[{\"nope\":1}]}" }) |text| {
        @memcpy(region.bytes[0..text.len], text);
        try std.testing.expect(std.meta.isError(support.decodeArena(zerde.json, Picks, &arena, region.base(), region.bytes[0..text.len], .{}, cfg)));
        try std.testing.expectEqual(@as(usize, 0), arena.end_index);
    }
}

test "a bool on the wire is 0 or 1, and anything else is refused, alone or in a list" {
    const Flags = struct { flag: bool, flags: []const bool, pair: [2]bool };
    try std.testing.expect(wire.Wire(bool) == u8);
    var region: Region = .{};
    var arena = std.heap.FixedBufferAllocator.init(region.bytes[256..]);
    const mem = region.memory();
    const good = try support.toWire(Flags, arena.allocator(), mem, .{ .flag = true, .flags = &.{ true, false, true }, .pair = .{ false, true } });
    try std.testing.expectEqual(@as(u8, 1), good.flag);
    try std.testing.expectEqual(@as([2]u8, .{ 0, 1 }), good.pair);
    const back = try wire.fromWire(Flags, null, arena.allocator(), mem, good);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true }, back.flags);
    // A byte that is neither, in each place a bool can be.
    var bad = good;
    bad.flag = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, bad));
    bad = good;
    bad.pair[1] = 7;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, bad));
    const list = try wire.Memory.resolve(mem, good.flags, 1, 1);
    @constCast(list)[1] = 2;
    try std.testing.expectError(error.InvalidTag, wire.fromWire(Flags, null, arena.allocator(), mem, good));
    // And through encode: nothing is written for it that a reader would take for a bool.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var scratch: [512]u8 = undefined;
    var scratch_arena = std.heap.FixedBufferAllocator.init(&scratch);
    try std.testing.expectError(error.InvalidTag, wire.encode(zerde.json, Flags, &scratch_arena, mem, good, &out.writer, .{}, .{}, .{ .limits = .{ .max_items = 16 } }));
}

// ---- the arena bound is within a small factor of the worst the input can cost ------------------------------------

fn Request(comptime R: type) type {
    const Effect = struct {
        key: zerde.ByteString,
        record_type: []const u8,
        payload: zerde.ByteString,
        meta: R,
        note: ?zerde.ByteString = null,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{
            .key = .{ .max_len = 1024 },
            .record_type = .{ .min_len = 1, .max_len = 63 },
            .payload = .{ .max_len = 262144 },
            .meta = .{ .max_len = 16384 },
            .note = .{ .optional = .absent, .max_len = 16384 },
        } };
    };
    return struct {
        effects: []const Effect,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .effects = .{ .max_len = 64 } } };
    };
}

test "a CBOR request's bound is small next to its field bounds, and holds for chunked strings and nested raw keys" {
    const Req = Request(zerde.cbor.Raw);
    const cfg = .{ .limits = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Req, .{}, cfg);
    // The fields alone allow 64 effects of 262144 + 16384 +  bytes: tens of megabytes. The input is 32 KiB.
    // Chunked text everywhere, as many chunks as the input holds: each string is assembled in the arena.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x98, 64 });
    for (0..64) |_| {
        try input.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x5f, 0x41, 1, 0x41, 2, 0xff });
        try input.appendSlice(allocator, &.{ 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x7f, 0x61, 'a', 0x61, 'b', 0xff });
        try input.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x5f, 0x41, 1, 0xff });
        try input.appendSlice(allocator, &.{ 0x64, 'm', 'e', 't', 'a', 0xa0 });
    }
    const used = try decodeWithin(zerde.cbor, Req, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // One effect whose raw meta is a chain of maps used as keys, as deep as the config allows.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81, 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a', 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x64, 'm', 'e', 't', 'a' });
    // meta = { K(0): 0 } with K(i) = { K(i + 1): 0 } and, innermost, a map of 3000 entries: every level's key holds all
    // of that, and only the outermost is made canonical.
    var level: std.ArrayList(u8) = .empty;
    defer level.deinit(allocator);
    try level.appendSlice(allocator, &.{ 0xb9, 0x0b, 0xb8 });
    for (0..3000) |key| try level.appendSlice(allocator, &.{ 0x19, @intCast(key >> 8), @intCast(key & 0xff), 0x00 });
    for (0..10) |_| {
        var next: std.ArrayList(u8) = .empty;
        try next.append(allocator, 0xa1);
        try next.appendSlice(allocator, level.items);
        try next.append(allocator, 0x00);
        level.deinit(allocator);
        level = next;
    }
    try deep.append(allocator, 0xa1);
    try deep.appendSlice(allocator, level.items);
    try deep.append(allocator, 0x00);
    const deep_used = try decodeWithin(zerde.cbor, Req, bound, deep.items, cfg);
    try std.testing.expect(deep_used <= bound.output);
    // The input the bound relies on is enforced.
    var big: [40000]u8 = undefined;
    @memset(&big, 0);
    try std.testing.expectError(error.InputTooLarge, decodeWithin(zerde.cbor, Req, bound, &big, cfg));
}

test "a JSON request's bound holds for escaped strings and base64 bytes, as many as the input allows" {
    const Req = Request([]const u8);
    const cfg = .{ .limits = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Req, .{}, cfg);
    try std.testing.expect(bound.total() < 1_500_000);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try input.append(allocator, ',');
        // Escaped text in every string, base64 in every byte string, within what 32 KiB holds in 64 effects.
        try input.appendSlice(allocator, "{\"key\":\"AAEC\",\"record_type\":\"\\n\\n\",\"payload\":\"AAECAwQFBgcICQoL\",\"meta\":\"\\t\\t\\t\\t\\t\\t\\t\\t\",\"note\":\"AAEC\"}");
    }
    try input.appendSlice(allocator, "]}");
    try std.testing.expect(input.items.len <= 32768);
    const used = try decodeWithinAs(zerde.json, Req, bound, input.items, .{ .bytes = .base64 }, cfg);
    try std.testing.expect(used <= bound.output);
    // Many tiny escaped strings: each costs a buffer's first capacity, so the count is what the bound must charge.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try many.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try many.append(allocator, ',');
        try many.appendSlice(allocator, "{\"key\":\"AA\\/\\/\",\"record_type\":\"\\n\",\"payload\":\"AA\\/\\/\",\"meta\":\"\\n\",\"note\":\"AA\\/\\/\"}");
    }
    try many.appendSlice(allocator, "]}");
    const many_used = try decodeWithinAs(zerde.json, Req, bound, many.items, .{ .bytes = .base64 }, cfg);
    try std.testing.expect(many_used <= bound.output);
    // The worst the input can do: base64 in every payload with one escape to force a rewrite, so each is
    // built as a token and decoded. 1.75 times the input, and the bound is under twice that.
    var worst: std.ArrayList(u8) = .empty;
    defer worst.deinit(allocator);
    try worst.appendSlice(allocator, "{\"effects\":[");
    for (0..64) |index| {
        if (index != 0) try worst.append(allocator, ',');
        try worst.appendSlice(allocator, "{\"key\":\"\",\"record_type\":\"a\",\"payload\":\"");
        for (0..396) |_| try worst.append(allocator, 'A');
        try worst.appendSlice(allocator, "\\/AAA\",\"meta\":\"\"}");
    }
    try worst.appendSlice(allocator, "]}");
    try std.testing.expect(worst.items.len <= 32768);
    const worst_used = try decodeWithinAs(zerde.json, Req, bound, worst.items, .{ .bytes = .base64 }, cfg);
    try std.testing.expect(worst_used <= bound.output);
    try std.testing.expect(worst_used * 3 > bound.output);
}

test "arena bound figures, from small schemas, for the parts of the model" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const Row = struct {
        a: u32,
        b: u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Rows = struct {
        rows: []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 10 } } };
    };
    const Text = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    const Blob2 = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 90 } } };
    };
    const Raws = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
    };
    const Pool = struct {
        grid: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Times = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 5, .elem = .{ .max_len = 20 } } } };
    };
    // Worked by hand: a list of ten 8-byte rows grows through one capacity of 17 (17 * 8 + 3 bytes), is copied to
    // its exact size (83) and its wire array is 10 * 8 + 16; and the slack is 256.
    try std.testing.expectEqual(@as(usize, 139 + 83 + 256), wire.sizes(.{ .whole = zerde.json }, Rows, .{}, .{}).total());
    // A string of at most 100 bytes costs 100 (it is measured first and written once, exactly sized); with an input of 10 bytes
    // the strings hold at most 10.
    try std.testing.expectEqual(@as(usize, 100 + 256), wire.sizes(.{ .whole = zerde.json }, Text, .{}, .{}).total());
    try std.testing.expectEqual(@as(usize, 10 + 256), wire.sizes(.{ .whole = zerde.json }, Text, .{}, .{ .limits = .{ .max_input_bytes = 10 } }).total());
    // Two strings: both held.
    const Two = struct {
        a: []const u8,
        b: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .a = .{ .max_len = 100 }, .b = .{ .max_len = 40 } } };
    };
    try std.testing.expectEqual(@as(usize, 140 + 256), wire.sizes(.{ .whole = zerde.json }, Two, .{}, .{}).total());
    // Bytes: the 90 they decode to; the base64 is decoded from the input, or from its unescaped text a chunk at a time.
    try std.testing.expectEqual(@as(usize, 90 + 256), wire.sizes(.{ .whole = zerde.json }, Blob2, .{}, .{}).total());
    // A raw item of 400 bytes: its keys at 101 levels (four bytes each), or at the two the config allows below the
    // two that hold it; a raw item itself is never copied.
    try std.testing.expectEqual(@as(usize, 187419), wire.sizes(.{ .whole = zerde.cbor }, Raws, .{}, .{}).total());
    try std.testing.expectEqual(@as(usize, 24751), wire.sizes(.{ .whole = zerde.cbor }, Raws, .{}, .{ .limits = .{ .max_depth = 4 } }).total());
    // Lists with no bound of their own share the one budget of 100 items, whatever the nesting.
    try std.testing.expectEqual(@as(usize, 8556), wire.sizes(.{ .whole = zerde.json }, Pool, .{}, .{ .limits = .{ .max_items = 100, .max_string_len = 8 } }).total());
    try std.testing.expect(wire.sizes(.{ .whole = zerde.json }, Pool, .{}, .{ .limits = .{ .max_items = 200, .max_string_len = 8 } }).total() > 8556);
    // Lists of lists with bounds of their own multiply: three lists of at most four rows each.
    const Nest = struct {
        rows: []const []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 3, .elem = .{ .max_len = 4 } } } };
    };
    // A list that draws on the budget, holding a struct with a list of its own bound: the 100 items of the budget each
    // cost a bounded list, once per item, not per level.
    const Held = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .xs = .{ .max_len = 5 } } };
    };
    const Drawn = struct {
        held: []const Held,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Ints = struct {
        xs: []const u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // By hand: the outer list of 8-byte wire spans, 139 + 27; each of the three inner lists of 8-byte rows, 139 + 35.
    try std.testing.expectEqual(@as(usize, 166 + 3 * 174 + 256), wire.sizes(.{ .whole = zerde.json }, Nest, .{}, .{}).total());
    // The budget alone, per item: a list of one element costs (142 for 33 u32s grown to and copied) over two items.
    try std.testing.expectEqual(@as(usize, 71 * 100 + 256), wire.sizes(.{ .whole = zerde.json }, Ints, .{}, .{ .limits = .{ .max_items = 100 } }).total());
    // Charged per item: the array of 8-byte wire lists, grown and copied, over the items of the budget: 75 an item.
    try std.testing.expectEqual(@as(usize, 75 * 100 + 256), wire.sizes(.{ .whole = zerde.json }, Drawn, .{}, .{ .limits = .{ .max_items = 100 } }).total());
    // Strings in a list with a max_len and elem bounds: five of at most twenty bytes (the list of 8-byte spans grows through 139 and is copied to 43; 182 in all).
    try std.testing.expectEqual(@as(usize, 182 + 100 + 256), wire.sizes(.{ .whole = zerde.json }, Times, .{}, .{}).total());
}

test "a sorted map is a list of its pairs one level below it: its figure, at the last level of max_depth" {
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const Held = struct {
        m: zerde.SortedMap([]const u8),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .m = .{ .max_len = 64 } } };
    };
    const cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64, .max_depth = 2 } };
    // By hand: 64 pairs of two 8-byte spans, allocated once (64 * 16 + 3), and 64 keys and 64 values of 64 bytes each.
    try std.testing.expectEqual(@as(usize, 1027 + 8192 + 256), (comptime wire.sizes(.resumable, Held, .{}, cfg)).output);
    // The keys are copied into the output of a stream decode, the values are left in the stream.
    try std.testing.expectEqual(@as(usize, 1027 + 4096 + 256), (comptime wire.sizes(.stream, Held, .{}, cfg)).output);
}

test "a Raw item is as long as its read allows: max_string_len bounds it as it arrives in pieces, max_input_bytes whole" {
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    const Bounded = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
    };
    const Free = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // A whole read applies `max_string_len` to each string inside the item, so it does not shorten the item: the figures
    // are those of 400 bytes, as for `max_len` = 400 alone.
    try std.testing.expectEqual(@as(usize, 187419), wire.sizes(.{ .whole = zerde.cbor }, Bounded, .{}, .{ .limits = .{ .max_string_len = 64 } }).total());
    try std.testing.expectEqual(@as(usize, 187419), wire.sizes(.{ .whole = zerde.cbor }, Bounded, .{}, .{ .limits = .{ .max_input_bytes = 1000 } }).total());
    try std.testing.expectEqual(@as(usize, 187419), wire.sizes(.{ .whole = zerde.cbor }, Free, .{}, .{ .limits = .{ .max_input_bytes = 400 } }).total());
    // A resumable read copies the item into the output, and holds it to `max_string_len` as it does a string.
    const resumed: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 64 } };
    try std.testing.expectEqual(@as(usize, 64 + 256), (comptime wire.sizes(.resumable, Bounded, .{}, resumed)).output);

    // 2,000 short keys in an item of 12,004 bytes, above `max_string_len`, which both reads whole take.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "\xa1\x61r\xb9\x07\xd0");
    for (0..2000) |i| {
        var key: [6]u8 = undefined;
        _ = std.fmt.bufPrint(&key, "\x64{d:0>4}\x01", .{i}) catch unreachable;
        try input.appendSlice(allocator, &key);
    }
    const cfg = .{ .limits = .{ .max_string_len = 64, .max_input_bytes = 16384 } };
    const typed = try zerde.parseSliceWith(zerde.cbor, Free, allocator, input.items, .{}, cfg);
    zerde.free(allocator, typed);
    _ = try decodeWithin(zerde.cbor, Free, comptime wire.sizes(.{ .whole = zerde.cbor }, Free, .{}, cfg), input.items, cfg);
}

// ---- pooled transient, union variant bounds, strict mode, large limits -----------------------------

test "a pooled list of long escaped strings fits an arena of exactly the bound" {
    const Pooled = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const cfg = .{ .limits = .{ .max_items = 4, .max_string_len = 1000 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Pooled, .{}, cfg);
    // One string of 1000 bytes built while the list holds nothing else: its buffer is 1.5 times its length and 128 more.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "{\"names\":[\"");
    for (0..999) |_| try input.append(allocator, 'a');
    try input.appendSlice(allocator, "\\n\"]}");
    const used = try decodeWithin(zerde.json, Pooled, bound, input.items, cfg);
    try std.testing.expect(used <= bound.output);
    // The smallest arena that works is found by trying: it holds the string's buffer, 1.5 times its length. (The bound
    // charges each item of the budget a string, so the term for the buffer is not what decides it here; it is pinned
    // by the figure of a pooled string in the bound figures above.)
    var low: usize = 0;
    var high: usize = bound.total();
    while (low + 1 < high) {
        const middle = (low + high) / 2;
        const region = try allocator.alignedAlloc(u8, .@"16", input.items.len + middle);
        defer allocator.free(region);
        @memcpy(region[0..input.items.len], input.items);
        var arena = std.heap.FixedBufferAllocator.init(region[input.items.len..]);
        if (support.decodeArena(zerde.json, Pooled, &arena, @intFromPtr(region.ptr), region[0..input.items.len], .{}, cfg)) |_| {
            high = middle;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            low = middle;
        }
    }
    try std.testing.expect(high >= 1000);
    try std.testing.expect(high <= bound.total());
}

test "a bound set on a union variant applies to its payload, and to the arena bound" {
    const Choice = union(enum) {
        raw: zerde.cbor.Raw,
        text: []const u8,
        none,
        pub const serde = .{ .fields = .{ .raw = .{ .max_len = 64 }, .text = .{ .max_len = 5 } } };
    };
    const Holder = struct {
        c: Choice,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The typed read applies them.
    const ok = try zerde.cbor.parseSlice(Holder, allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x64, 't', 'e', 'x', 't', 0x65, 'h', 'e', 'l', 'l', 'o' });
    defer zerde.free(allocator, ok);
    try std.testing.expectEqualStrings("hello", ok.c.text);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Holder, allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x64, 't', 'e', 'x', 't', 0x66, 'h', 'e', 'l', 'l', 'o', '!' }));
    var long_raw: std.ArrayList(u8) = .empty;
    defer long_raw.deinit(allocator);
    try long_raw.appendSlice(allocator, &.{ 0xa1, 0x61, 'c', 0xa1, 0x63, 'r', 'a', 'w', 0x58, 100 });
    for (0..100) |_| try long_raw.append(allocator, 0);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Holder, allocator, long_raw.items));
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSlice(struct { c: union(enum) {
        text: []const u8,
        pub const serde = .{ .fields = .{ .text = .{ .max_len = 3 } } };
    } }, allocator, "{\"c\":{\"text\":\"abcd\"}}"));
    // The arena bound uses them: a 16 MiB string allowance does not make a 64-byte raw item cost 16 MiB.
    const loose = .{ .limits = .{ .max_string_len = 16 * 1024 * 1024 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Holder, .{}, loose);
    try std.testing.expect(bound.total() < 100_000);
    reflectVariantBounds: {
        const variants = comptime zerde.reflect.variants(Choice, .{});
        try std.testing.expectEqual(@as(usize, 64), variants[0].bounds.max_len);
        try std.testing.expectEqual(@as(usize, 5), variants[1].bounds.max_len);
        break :reflectVariantBounds;
    }
}

test "a strict read allocates a list of large items once, however little of the input each takes" {
    // An item takes five bytes of input and more than a hundred on the wire, so the list is larger than what a read allocates on a claim. The list in
    // each item takes the memory after it, so a list that grew would move and need more than its size.
    const Item = struct {
        a: ?u64,
        b: ?u64,
        c: ?u64,
        d: ?u64,
        e: ?u64,
        f: ?u64,
        g: ?u64,
        l: []const u64,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .l = .{ .max_len = 1 } } };
    };
    const T = struct {
        items: []const Item,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .items = .{ .max_len = 2000 } } };
    };
    const cfg = .{ .limits = .{ .max_items = 16384, .max_string_len = 16, .max_input_bytes = 16384, .max_depth = 4 }, .mode = zerde.cbor.Mode.strict };
    const bound = comptime wire.sizes(.{ .whole = zerde.cbor }, T, .{}, cfg);
    const head = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x99, 0x07, 0xd0 };
    const items: [2000][5]u8 = @splat(.{ 0xa1, 0x61, 'l', 0x81, 0x01 });
    try std.testing.expect(try decodeWithin(zerde.cbor, T, bound, &(head ++ @as([10_000]u8, @bitCast(items))), cfg) <= bound.output);
}

test "a strict read rewrites no string and builds no list: the bound says so" {
    const Req = Request(zerde.cbor.Raw);
    const lenient_cfg = .{ .limits = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16 } };
    const strict_cfg = .{ .limits = .{ .max_items = 8192, .max_string_len = 262144, .max_input_bytes = 32768, .max_depth = 16 }, .mode = zerde.cbor.Mode.strict };
    const lenient = comptime wire.sizes(.{ .whole = zerde.cbor }, Req, .{}, lenient_cfg);
    const strict_bound = comptime wire.sizes(.{ .whole = zerde.cbor }, Req, .{}, strict_cfg);
    try std.testing.expect(strict_bound.total() < lenient.total());
    // The effects list is a definite array of 64: 64 * 128 bytes of Effect and the wire copy, exactly, and the
    // reader's keys for a raw item; no string, no growth.
    try std.testing.expect(strict_bound.total() < lenient.total() - 2 * 32768 + 1);
    // Strict input at the worst: a deterministic raw item that is a chain of maps used as keys, in 64 effects of
    // definite strings and arrays, decoded into an arena of exactly the strict bound.
    var inner: std.ArrayList(u8) = .empty;
    defer inner.deinit(allocator);
    try inner.appendSlice(allocator, &.{ 0xb9, 0x0b, 0xb8 });
    for (0..3000) |key| {
        if (key < 24) {
            try inner.appendSlice(allocator, &.{ @intCast(key), 0x00 });
        } else if (key < 256) {
            try inner.appendSlice(allocator, &.{ 0x18, @intCast(key), 0x00 });
        } else {
            try inner.appendSlice(allocator, &.{ 0x19, @intCast(key >> 8), @intCast(key & 0xff), 0x00 });
        }
    }
    for (0..5) |_| {
        var next: std.ArrayList(u8) = .empty;
        try next.append(allocator, 0xa1);
        try next.appendSlice(allocator, inner.items);
        try next.append(allocator, 0x00);
        inner.deinit(allocator);
        inner = next;
    }
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81 });
    // An effect's keys in the order a strict read needs: key, meta, payload, record_type.
    try input.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a' });
    try input.appendSlice(allocator, inner.items);
    try input.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a' });
    const used = try decodeWithin(zerde.cbor, Req, strict_bound, input.items, strict_cfg);
    try std.testing.expect(used <= strict_bound.output);
    // Many effects, definite everything.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(allocator);
    try many.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x98, 64 });
    for (0..64) |_| {
        try many.appendSlice(allocator, &.{ 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a', 0xa0 });
        try many.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x61, 'a' });
    }
    const used_many = try decodeWithin(zerde.cbor, Req, strict_bound, many.items, strict_cfg);
    try std.testing.expect(used_many <= strict_bound.output);
    // The lenient reader would have been refused what the strict bound relies on: chunked text is not strict.
    var chunked: std.ArrayList(u8) = .empty;
    defer chunked.deinit(allocator);
    try chunked.appendSlice(allocator, &.{ 0xa1, 0x67, 'e', 'f', 'f', 'e', 'c', 't', 's', 0x81, 0xa4, 0x63, 'k', 'e', 'y', 0x41, 1, 0x64, 'm', 'e', 't', 'a', 0xa0 });
    try chunked.appendSlice(allocator, &.{ 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x41, 1, 0x6b, 'r', 'e', 'c', 'o', 'r', 'd', '_', 't', 'y', 'p', 'e', 0x7f, 0x61, 'a', 0xff });
    try std.testing.expectError(error.NonDeterministicEncoding, decodeWithin(zerde.cbor, Req, strict_bound, chunked.items, strict_cfg));
}

test "figures for a strict read, and for a union variant that holds a bounded list" {
    const Row = struct {
        a: u32,
        b: u32,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const Rows = struct {
        rows: []const Row,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .rows = .{ .max_len = 10 } } };
    };
    const Text = struct {
        s: []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .s = .{ .max_len = 100 } } };
    };
    const Blob3 = struct {
        b: zerde.ByteString,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .b = .{ .max_len = 90 } } };
    };
    const strict_cfg: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    // Nothing is rewritten and each list is allocated once, at its exact size: 10 * 8 + 3, the wire array 10 * 8 + 16.
    try std.testing.expectEqual(@as(usize, 256), wire.sizes(.{ .whole = zerde.cbor }, Text, .{}, strict_cfg).total());
    // A raw item of a strict read keeps no key record: it costs nothing, and a lenient one is charged for them.
    const Raws4 = struct {
        r: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .r = .{ .max_len = 400 } } };
    };
    try std.testing.expectEqual(@as(usize, 256), wire.sizes(.{ .whole = zerde.cbor }, Raws4, .{}, strict_cfg).total());
    try std.testing.expect(wire.sizes(.{ .whole = zerde.cbor }, Raws4, .{}, .{}).total() > 100_000);
    // And it decodes a raw item of 130 integer keys in an arena of exactly that.
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(allocator);
    try keys.appendSlice(allocator, &.{ 0xa1, 0x61, 'r', 0xb8, 130 });
    for (0..130) |index| try keys.appendSlice(allocator, &.{ 0x18, @as(u8, @intCast(index + 24)), 0x00 });
    const used = try decodeWithin(zerde.cbor, Raws4, .{ .output = 256, .scratch = 0 }, keys.items, strict_cfg);
    try std.testing.expectEqual(@as(usize, 0), used);
    try std.testing.expectEqual(@as(usize, 256), wire.sizes(.{ .whole = zerde.cbor }, Blob3, .{}, strict_cfg).total());
    try std.testing.expectEqual(@as(usize, 83 + 256), wire.sizes(.{ .whole = zerde.cbor }, Rows, .{}, strict_cfg).total());
    // A strict list that draws on the budget costs its size and alignment per item.
    const Drawn = struct {
        xs: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try std.testing.expectEqual(@as(usize, (8 + 4) * 10 + 256), wire.sizes(.{ .whole = zerde.cbor }, Drawn, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_items = 10 } }).total());
    // A variant with a list of its own bound: typed 139 + 35, wire 4 * 8 + 16, with no budget needed.
    const Pick = union(enum) {
        rows: []const Row,
        none,
        pub const serde = .{ .fields = .{ .rows = .{ .max_len = 4 } } };
    };
    try std.testing.expectEqual(@as(usize, 139 + 35 + 256), wire.sizes(.{ .whole = zerde.json }, Pick, .{}, .{}).total());
}

test "the bound is computed in 64 bits, so limits that overflow a 32-bit usize do not stop it" {
    const Big = struct {
        names: []const []const u8,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .names = .{ .max_len = 4096 } } };
    };
    // 4,096 strings of 4 MiB each is 16 GiB by the fields; the input of 8 MiB is what the bound rests on.
    const cfg = .{ .limits = .{ .max_items = 8192, .max_string_len = 4 * 1024 * 1024, .max_input_bytes = 8 * 1024 * 1024 } };
    const bound = comptime wire.sizes(.{ .whole = zerde.json }, Big, .{}, cfg);
    try std.testing.expect(bound.total() > 8 * 1024 * 1024 and bound.total() < 16 * 1024 * 1024);
    // (19,227,081 on a 64-bit target and 19,043,431 on wasm32, where slices are half the size: the arithmetic is in 64 bits.)
}

// ---- a list that draws on the shared budget holds lists of a larger element --------------------------------------

const BudgetBig = struct {
    x: [512]u8,
    id: u64 = 0,
    pub const serde = .{ .deny_unknown_fields = true, .bytes = .string };
};

const BudgetSmall = struct {
    big: []const BudgetBig,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
};

const BudgetTop = struct {
    rows: []const BudgetSmall,
    pub const serde = .{ .deny_unknown_fields = true };
};

fn budgetRows(arena: std.mem.Allocator, count: usize) ![]BudgetSmall {
    const rows = try arena.alloc(BudgetSmall, count);
    for (rows) |*row| {
        const big = try arena.alloc(BudgetBig, 1);
        big[0] = .{ .x = @splat('a'), .id = 5 };
        row.* = .{ .big = big };
    }
    return rows;
}

test "the lists below a list with no bound of its own are charged at their own element size, for encode" {
    // Two rows of one 512-byte element each, in a budget of 8 items.
    const read = .{ .limits = .{ .max_string_len = 8, .max_items = 8 } };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value: BudgetTop = .{ .rows = try budgetRows(arena_state.allocator(), 2) };
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..8192]);
    const w = try support.toWire(BudgetTop, build.allocator(), region.memory(), value);
    // encode: the rebuild takes the array of two rows and the two arrays of 512 bytes.
    const bound = comptime wire.encodeArenaSize(zerde.json, BudgetTop, .{}, read);
    const peak = try rebuildPeak(BudgetTop, zerde.json, read, region.memory(), w);
    try std.testing.expect(peak >= 2 * 520);
    try std.testing.expect(peak <= bound);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var spare = std.heap.FixedBufferAllocator.init(region.bytes[8192..][0..bound]);
    try wire.encode(zerde.json, BudgetTop, &spare, region.memory(), w, &out.writer, .{}, .{}, read);
}

test "the lists below a list with no bound of its own are charged at their own element size, for decode" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const value: BudgetTop = .{ .rows = try budgetRows(arena_state.allocator(), 2) };
    var region: Region = .{};
    // decode: the value as JSON, in a region of its sizes. A read also counts the keys and the arrays, so its budget is larger.
    const read_all = .{ .limits = .{ .max_string_len = 600, .max_items = 24 } };
    const sizes = comptime wire.sizes(.{ .whole = zerde.json }, BudgetTop, .{}, read_all);
    try std.testing.expect(sizes.output >= 2 * 520);
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    try zerde.serializeWith(zerde.json, &input.writer, value, .{}, .{});
    @memcpy(region.bytes[0..input.written().len], input.written());
    const output = region.bytes[std.mem.alignForward(usize, input.written().len, 16)..][0..sizes.output];
    var scratch: [64]u8 = undefined;
    const decoded = try wire.decode(zerde.json, BudgetTop, output, scratch[0..sizes.scratch], region.base(), region.bytes[0..input.written().len], .{}, read_all);
    try std.testing.expect(decoded.used <= sizes.output);
    try std.testing.expect(decoded.used >= 2 * 520);
}

test "a validator below a list with no bound of its own is counted in the scratch" {
    const Holder = struct {
        raw: zerde.cbor.Raw,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .raw = .{ .max_len = 8, .validate = hungry, .validate_bytes = 100 } } };
    };
    const Top = struct {
        rows: []const Holder,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const lone = comptime wire.sizes(.{ .whole = zerde.cbor }, struct {
        raw: zerde.cbor.Raw,
        pub const serde = Holder.serde;
    }, .{}, .{ .limits = .{ .max_string_len = 8, .max_items = 20 } });
    try std.testing.expectEqual(lone.scratch, (comptime wire.sizes(.{ .whole = zerde.cbor }, Top, .{}, .{ .limits = .{ .max_string_len = 8, .max_items = 20 } })).scratch);
}

test "the shared budget of a list is charged at the size and alignment of the largest list below it" {
    // The figures are those of 64-bit pointers.
    if (@sizeOf(usize) <= 4) return error.SkipZigTest;
    // Each budget item is at most one 520-byte element plus its 8-byte alignment, not the 8-byte row that holds the list.
    inline for (.{ 4, 16, 100 }) |n| {
        try std.testing.expectEqual(@as(usize, (520 + 8) * n), comptime wire.encodeArenaSize(zerde.json, BudgetTop, .{}, .{ .limits = .{ .max_items = n } }));
        // And a decode, whose lists are charged the same, with the slack of the output on top.
        try std.testing.expectEqual(@as(usize, 528 * n + 256), (comptime wire.sizes(.{ .whole = zerde.cbor }, BudgetTop, .{}, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 600, .max_items = n } })).output);
    }
}

test "toWire writes the presence byte 1 and the index of the variant as its tag" {
    var region: Region = .{};
    var build = std.heap.FixedBufferAllocator.init(region.bytes[0..1024]);
    const some = try support.toWire(?u32, build.allocator(), region.memory(), 7);
    try std.testing.expectEqual(@as(u8, 1), some.present);
    try std.testing.expectEqual(@as(u32, 7), some.value);
    try std.testing.expectEqual(@as(u8, 0), (try support.toWire(?u32, build.allocator(), region.memory(), null)).present);
    const Choice = union(enum) { a: u8, b: u16, c: u32, d };
    const c = try support.toWire(Choice, build.allocator(), region.memory(), .{ .c = 9 });
    try std.testing.expectEqual(@as(u8, 2), c.tag);
    try std.testing.expectEqual(@as(u32, 9), c.payload.c);
    try std.testing.expectEqual(@as(u8, 3), (try support.toWire(Choice, build.allocator(), region.memory(), .d)).tag);
}

test "lists that share the budget are charged by the most, not the sum, of what one item of it can cost" {
    const Big = struct {
        x: [512]u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    // The large bounded list makes the cap generous, so the shared lists are charged by their own figure.
    const One = struct {
        a: []const u16,
        big: []const Big,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
    };
    const Two = struct {
        a: []const u16,
        b: []const u16,
        big: []const Big,
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .big = .{ .max_len = 1 } } };
    };
    const read: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 100 } };
    try std.testing.expectEqual(comptime wire.sizes(.{ .whole = zerde.cbor }, One, .{}, read), comptime wire.sizes(.{ .whole = zerde.cbor }, Two, .{}, read));
}
