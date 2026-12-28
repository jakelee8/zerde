//! `Raw` items, extras, and reflection.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const expectCborBytes = support.expectCborBytes;
const expectJsonText = support.expectJsonText;
const expectCborError = support.expectCborError;
const expectJsonError = support.expectJsonError;
const Shape = support.Shape;
const Op = support.Op;
const Level = support.Level;
const Framed = support.Framed;
const FramedJson = support.FramedJson;
const WithExtras = support.WithExtras;
const WithExtrasJson = support.WithExtrasJson;
const Id = support.Id;
const check = support.check;
const wire = support.wire;

// ---- Raw ---------------------------------------------------------------------------------------------

test "a CBOR Raw is the item's own bytes, whatever its spelling" {
    // meta is an indefinite map with a non-minimal head and a chunked string: a lenient read keeps it as it is.
    const meta = [_]u8{ 0xbf, 0x61, 'k', 0x9f, 0x18, 0x01, 0x02, 0xff, 0x61, 'j', 0x7f, 0x61, 'a', 0x61, 'b', 0xff, 0xff };
    const input = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ meta ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09 };
    const decoded = try zerde.cbor.parseSlice(Framed, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(u8, 7), decoded.id);
    try std.testing.expectEqualSlices(u8, &meta, decoded.meta.bytes);
    try std.testing.expectEqual(@as(?u8, 9), decoded.after);
    // A default write puts it back unchanged inside the map around it.
    try expectCborBytes(&([_]u8{ 0xbf, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ meta ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09, 0xff }), decoded, .{}, .{});
    // A deterministic write promises deterministic bytes, so it refuses what is not, and takes it
    // once canonicalized: the map sorted, definite, the chunks joined, the head shortened.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.serializeWith(zerde.cbor, &out.writer, decoded, .{}, .{ .deterministic = true }));
    const canonical = try zerde.cbor.canonicalize(allocator, decoded.meta.bytes);
    defer allocator.free(canonical);
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x61, 'j', 0x62, 'a', 'b', 0x61, 'k', 0x82, 0x01, 0x02 }, canonical);
    const fixed = Framed{ .id = 7, .meta = .{ .bytes = canonical }, .after = 9 };
    try expectCborBytes(&([_]u8{ 0xa3, 0x62, 'i', 'd', 0x07, 0x64, 'm', 'e', 't', 'a' } ++ [_]u8{ 0xa2, 0x61, 'j', 0x62, 'a', 'b', 0x61, 'k', 0x82, 0x01, 0x02 } ++ [_]u8{ 0x65, 'a', 'f', 't', 'e', 'r', 0x09 }), fixed, .{}, .{ .deterministic = true });
    // Any item can be raw: a scalar, an array, a tagged value.
    inline for (.{ &[_]u8{ 0x82, 0x01, 0x02 }, &[_]u8{ 0xc1, 0x1a, 0x00, 0x00, 0x00, 0x01 }, &[_]u8{0xf5} }) |item| {
        const bytes = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a' } ++ item.*;
        const one = try zerde.cbor.parseSlice(Framed, allocator, &bytes);
        defer zerde.free(allocator, one);
        try std.testing.expectEqualSlices(u8, item, one.meta.bytes);
    }
}

test "a CBOR Raw is validated like any item, in the read's mode and limits" {
    const head = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a' };
    const cases = [_]struct { item: []const u8, err: anyerror }{
        .{ .item = &.{ 0x82, 0x01 }, .err = error.UnexpectedEndOfInput }, // truncated
        .{ .item = &.{ 0x62, 0xc3, 0x28 }, .err = error.InvalidUtf8 },
        .{ .item = &.{ 0xa2, 0x01, 0x00, 0x01, 0x00 }, .err = error.DuplicateField },
        .{ .item = &.{0xff}, .err = error.InvalidAdditionalInfo },
        .{ .item = &.{ 0xf8, 0x10 }, .err = error.InvalidSimpleValue },
    };
    for (cases) |case| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &head);
        try input.appendSlice(allocator, case.item);
        try expectCborError(Framed, case.err, input.items);
    }
    // Strict refuses a Raw that is not deterministic; lenient takes it.
    const loose = head ++ [_]u8{ 0x9f, 0x01, 0xff };
    const kept = try zerde.cbor.parseSliceWith(Framed, allocator, &loose, .{}, .{});
    zerde.free(allocator, kept);
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(Framed, allocator, &loose, .{}, strict));
    // Limits count inside it: depth, items, string length, and NaN.
    const deep = head ++ [_]u8{ 0x81, 0x81, 0x00 };
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(Framed, allocator, &deep, .{}, .{ .limits = .{ .max_depth = 2 } }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(Framed, allocator, &deep, .{}, .{ .limits = .{ .max_items = 6 } }));
    const nan = head ++ [_]u8{ 0xf9, 0x7e, 0x00 };
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceWith(Framed, allocator, &nan, .{}, .{ .refuse_non_finite = true }));
    const long = head ++ [_]u8{ 0x43, 1, 2, 3 };
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceWith(Framed, allocator, &long, .{}, .{ .limits = .{ .max_string_len = 2 } }));
}

test "Raw borrows the input when the parse aliases it, and owns a copy otherwise" {
    const input = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x00, 0x64, 'm', 'e', 't', 'a', 0x82, 0x01, 0x02 };
    const aliased = try zerde.cbor.parseSliceAliased(Framed, allocator, &input);
    const begin = @intFromPtr(&input);
    try std.testing.expect(@intFromPtr(aliased.meta.bytes.ptr) >= begin and @intFromPtr(aliased.meta.bytes.ptr) < begin + input.len);
    const owned = try zerde.cbor.parseSlice(Framed, allocator, &input);
    defer zerde.free(allocator, owned);
    try std.testing.expect(@intFromPtr(owned.meta.bytes.ptr) < begin or @intFromPtr(owned.meta.bytes.ptr) >= begin + input.len);
}

test "Raw in an array, an optional and a union" {
    const Holder = struct { items: []const zerde.cbor.Raw, maybe: ?zerde.cbor.Raw };
    const input = [_]u8{ 0xa2, 0x65, 'i', 't', 'e', 'm', 's', 0x82, 0x01, 0x61, 'x', 0x65, 'm', 'a', 'y', 'b', 'e', 0xf6 };
    const decoded = try zerde.cbor.parseSlice(Holder, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.items.len);
    try std.testing.expectEqualSlices(u8, &.{0x01}, decoded.items[0].bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 'x' }, decoded.items[1].bytes);
    try std.testing.expectEqual(@as(?zerde.cbor.Raw, null), decoded.maybe);
}

test "a JSON Raw is the value's own text without the whitespace around it" {
    const input = "{ \"id\" : 7 , \"meta\" :  { \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" }  , \"after\":9}";
    const decoded = try zerde.json.parseSlice(FramedJson, allocator, input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{ \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" }", decoded.meta.bytes);
    try expectJsonText("{\"id\":7,\"meta\":{ \"k\" : [ 1 , 2 ] , \"j\" : \"\\u0041\" },\"after\":9}", decoded, .{}, .{});
    // It is still checked: syntax, UTF-8, depth, items.
    try expectJsonError(FramedJson, error.UnexpectedToken, "{\"id\":1,\"meta\":{\"a\":}}");
    try expectJsonError(FramedJson, error.InvalidUtf8, "{\"id\":1,\"meta\":\"\xff\"}");
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(FramedJson, allocator, "{\"id\":1,\"meta\":[[1]]}", .{}, .{ .limits = .{ .max_depth = 2 } }));
    try std.testing.expectError(error.TooManyItems, zerde.json.parseSliceWith(FramedJson, allocator, "{\"id\":1,\"meta\":[1,2,3]}", .{}, .{ .limits = .{ .max_items = 5 } }));
}

// ---- extras ----------------------------------------------------------------------------------------------

fn MaybeExtrasOf(comptime R: type) type {
    return struct {
        id: u8,
        rest: ?R = null,

        pub const serde = .{ .extras = "rest", .deny_unknown_fields = true };
    };
}

const MaybeExtras = MaybeExtrasOf(zerde.cbor.Raw);

const MaybeExtrasJson = MaybeExtrasOf(zerde.json.Raw);

test "CBOR extras collect the unknown members as one map in key order" {
    // id, name, then z, a and bb in that order, which is not key order.
    const input = [_]u8{ 0xa5, 0x62, 'i', 'd', 0x01, 0x61, 'z', 0x81, 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'a', 0xf5, 0x62, 'b', 'b', 0x61, 'x' };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0x61, 'a', 0xf5, 0x61, 'z', 0x81, 0x01, 0x62, 'b', 'b', 0x61, 'x' }, decoded.rest.bytes);
    try std.testing.expectEqual(@as(u8, 1), decoded.id);
    // Written back, the extras are merged among the declared members in key order.
    try expectCborBytes(&.{
        0xa5,
        0x61,
        'a',
        0xf5,
        0x61,
        'z',
        0x81,
        0x01,
        0x62,
        'b',
        'b',
        0x61,
        'x',
        0x62,
        'i',
        'd',
        0x01,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
    }, decoded, .{}, .{ .deterministic = true });
    // And a deterministic read of that output reads it back as the same bytes.
    var out = try writeCbor(decoded, .{}, .{ .deterministic = true });
    defer out.deinit();
    const again = try zerde.cbor.parseSliceWith(WithExtras, allocator, out.written(), .{}, zerde.cbor.ReadConfig{ .mode = .strict });
    defer zerde.free(allocator, again);
    try std.testing.expectEqualSlices(u8, decoded.rest.bytes, again.rest.bytes);
}

test "without unknown members the extras are an empty map, or null for an optional" {
    const input = [_]u8{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n' };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{0xa0}, decoded.rest.bytes);
    try expectCborBytes(&input, decoded, .{}, .{ .deterministic = true });
    const maybe = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa1, 0x62, 'i', 'd', 0x01 });
    try std.testing.expectEqual(@as(?zerde.cbor.Raw, null), maybe.rest);
    try expectCborBytes(&.{ 0xa1, 0x62, 'i', 'd', 0x01 }, maybe, .{}, .{ .deterministic = true });
    // The default write puts the extras after the declared members.
    const extra = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa2, 0x61, 'a', 0x05, 0x62, 'i', 'd', 0x01 });
    defer zerde.free(allocator, extra);
    try expectCborBytes(&.{ 0xbf, 0x62, 'i', 'd', 0x01, 0x61, 'a', 0x05, 0xff }, extra, .{}, .{});
}

test "extras never hold a declared key, and an extras entry that repeats one is refused on write" {
    // The extras field's own name is an ordinary unknown key.
    const named = try zerde.cbor.parseSlice(MaybeExtras, allocator, &.{ 0xa2, 0x62, 'i', 'd', 0x01, 0x64, 'r', 'e', 's', 't', 0x07 });
    defer zerde.free(allocator, named);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x64, 'r', 'e', 's', 't', 0x07 }, named.rest.?.bytes);
    // An entry for `id` built by hand cannot be written, in any order.
    const clash = MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xa1, 0x62, 'i', 'd', 0x02 } } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, clash, .{}, .{ .deterministic = true }));
    try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.cbor, &out.writer, clash, .{}, .{}));
    // The same key twice in the input is refused on read, extras or not.
    try expectCborError(MaybeExtras, error.DuplicateField, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x61, 'a', 0x00, 0x61, 'a', 0x01 });
}

test "extras are checked as the read's mode and limits say" {
    // A key that is not text cannot be an extras key.
    try expectCborError(WithExtras, error.UnexpectedType, &.{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x05, 0x00 });
    // Strict refuses a non-deterministic value kept in extras; lenient keeps it as it is.
    const loose = [_]u8{ 0xa3, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x61, 'x', 0x9f, 0x01, 0xff };
    const kept = try zerde.cbor.parseSlice(WithExtras, allocator, &loose);
    defer zerde.free(allocator, kept);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'x', 0x9f, 0x01, 0xff }, kept.rest.bytes);
    try std.testing.expectError(error.NonDeterministicEncoding, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, zerde.cbor.ReadConfig{ .mode = .strict }));
    // Limits count inside it.
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, .{ .limits = .{ .max_depth = 1 } }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(WithExtras, allocator, &loose, .{}, .{ .limits = .{ .max_items = 7 } }));
}

test "a struct with extras inside another keeps its own" {
    const Outer = struct {
        inner: WithExtras,
        tag: u8,
        rest: zerde.cbor.Raw,

        pub const serde = .{ .extras = "rest" };
    };
    // Outer extras "p", then the inner struct with its own extras "q", then "tag", then outer extras "o".
    const input = [_]u8{
        0xa4,
        0x61,
        'p',
        0x01,
        0x65,
        'i',
        'n',
        'n',
        'e',
        'r',
        0xa3,
        0x62,
        'i',
        'd',
        0x01,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
        0x61,
        'q',
        0x02,
        0x63,
        't',
        'a',
        'g',
        0x03,
        0x61,
        'o',
        0x04,
    };
    const decoded = try zerde.cbor.parseSlice(Outer, allocator, &input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x61, 'q', 0x02 }, decoded.inner.rest.bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0xa2, 0x61, 'o', 0x04, 0x61, 'p', 0x01 }, decoded.rest.bytes);
    try std.testing.expectEqual(@as(u8, 3), decoded.tag);
}

test "JSON extras keep their members in input order, with values as read" {
    const input = "{\"id\":1,\"z\" : [ 1 , 2 ],\"name\":\"n\",\"k\\u00e9\":{ \"x\" : null }}";
    const decoded = try zerde.json.parseSlice(WithExtrasJson, allocator, input);
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{\"z\":[ 1 , 2 ],\"k\xc3\xa9\":{ \"x\" : null }}", decoded.rest.bytes);
    try expectJsonText("{\"id\":1,\"name\":\"n\",\"z\":[ 1 , 2 ],\"k\xc3\xa9\":{ \"x\" : null }}", decoded, .{}, .{});
    // No unknown members: `{}`, or null; both write nothing.
    const none = try zerde.json.parseSlice(WithExtrasJson, allocator, "{\"id\":1,\"name\":\"n\"}");
    defer zerde.free(allocator, none);
    try std.testing.expectEqualStrings("{}", none.rest.bytes);
    try expectJsonText("{\"id\":1,\"name\":\"n\"}", none, .{}, .{});
    const maybe = try zerde.json.parseSlice(MaybeExtrasJson, allocator, "{\"id\":1}");
    try expectJsonText("{\"id\":1}", maybe, .{}, .{});
}

test "a JSON extras member that repeats a declared one is refused, however it is escaped" {
    for ([_][]const u8{ "{\"id\":2}", "{\"\\u0069d\":2}", "{\"x\":1,\"i\\u0064\":2}", "{\"\\u0069\\u0064\":2}" }) |rest| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const clash = MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = rest } };
        try std.testing.expectError(error.DuplicateField, zerde.serializeWith(zerde.json, &out.writer, clash, .{}, .{}));
    }
    // Close but not equal is fine.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = "{\"idx\":2,\"i\":3,\"\\u00e9\":4}" } }, .{}, .{});
    try std.testing.expectEqualStrings("{\"id\":1,\"idx\":2,\"i\":3,\"\\u00e9\":4}", out.written());
    // A repeated key in the input is still refused as a duplicate.
    try expectJsonError(MaybeExtrasJson, error.DuplicateField, "{\"id\":1,\"id\":2}");
}

test "JSON extras are checked while they are read" {
    try expectJsonError(WithExtrasJson, error.UnexpectedToken, "{\"id\":1,\"name\":\"n\",\"x\":{\"a\":}}");
    try expectJsonError(WithExtrasJson, error.InvalidUtf8, "{\"id\":1,\"name\":\"n\",\"x\":\"\xff\"}");
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceWith(WithExtrasJson, allocator, "{\"id\":1,\"name\":\"n\",\"x\":[[1]]}", .{}, .{ .limits = .{ .max_depth = 2 } }));
}

test "extras keys are written escaped, and a malformed extras item is an error" {
    const decoded = try zerde.json.parseSlice(MaybeExtrasJson, allocator, "{\"id\":1,\"a\\\"b\":1,\"c\\nd\":2}");
    defer zerde.free(allocator, decoded);
    try std.testing.expectEqualStrings("{\"a\\\"b\":1,\"c\\nd\":2}", decoded.rest.?.bytes);
    try expectJsonText("{\"id\":1,\"a\\\"b\":1,\"c\\nd\":2}", decoded, .{}, .{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A Raw that is not a map cannot be extras.
    try std.testing.expectError(error.UnexpectedType, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{0x01} } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedType, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xbf, 0xff } } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedEndOfInput, zerde.serializeWith(zerde.cbor, &out.writer, MaybeExtras{ .id = 1, .rest = .{ .bytes = &.{ 0xa1, 0x61 } } }, .{}, .{}));
    try std.testing.expectError(error.UnexpectedToken, zerde.serializeWith(zerde.json, &out.writer, MaybeExtrasJson{ .id = 1, .rest = .{ .bytes = "[1]" } }, .{}, .{}));
}

test "extras that sort after a declared member are written after it" {
    // "zz" sorts after "id" and before "name"; "name2" after "name".
    const input = [_]u8{ 0xa4, 0x62, 'i', 'd', 0x01, 0x64, 'n', 'a', 'm', 'e', 0x61, 'n', 0x62, 'z', 'z', 0x02, 0x65, 'n', 'a', 'm', 'e', '2', 0x03 };
    const decoded = try zerde.cbor.parseSlice(WithExtras, allocator, &input);
    defer zerde.free(allocator, decoded);
    try expectCborBytes(&.{
        0xa4,
        0x62,
        'i',
        'd',
        0x01,
        0x62,
        'z',
        'z',
        0x02,
        0x64,
        'n',
        'a',
        'm',
        'e',
        0x61,
        'n',
        0x65,
        'n',
        'a',
        'm',
        'e',
        '2',
        0x03,
    }, decoded, .{}, .{ .deterministic = true });
}

// ---- reflection ---------------------------------------------------------------------------------------------

const Described = struct {
    key: zerde.ByteString,
    commit_time: [8]u8,
    record_type: []const u8,
    level: u8,
    state: Level,
    tags: []const u16,
    nick: ?[]const u8 = null,
    patch: ??u8 = null,
    meta: zerde.cbor.Raw,
    wired: Id,
    rest: ?zerde.cbor.Raw = null,

    pub const serde = .{
        .extras = "rest",
        .rename_all = .camelCase,
        .fields = .{
            .key = .{ .key = 0, .max_len = 1024 },
            .commit_time = .{ .key = 1 },
            .record_type = .{ .key = 2, .min_len = 1, .max_len = 63 },
            .level = .{ .key = 3, .min = 1, .max = 9 },
            .state = .{ .key = 4 },
            .tags = .{ .rename = "labels", .max_len = 8 },
            .nick = .{ .optional = .absent },
        },
    };
};

test "reflect lists the fields of a struct as the typed layer sees them" {
    const info = comptime zerde.reflect.fields(Described, .{});
    comptime {
        check(info.len == 11, @src().line);
        check(std.mem.eql(u8, info[0].name, "key") and info[0].wire.integer == 0 and info[0].kind == .byte_string, @src().line);
        check(info[0].bounds.max_len == 1024 and info[0].bounds.min_len == 0, @src().line);
        check(info[1].kind == .byte_array and info[1].wire.integer == 1, @src().line);
        check(info[2].kind == .text and info[2].bounds.min_len == 1 and info[2].bounds.max_len == 63, @src().line);
        check(info[3].kind == .int and info[3].type == u8 and info[3].bounds.min.? == 1 and info[3].bounds.max.? == 9, @src().line);
        check(info[4].kind == .@"enum" and info[4].type == Level, @src().line);
        // A rename wins over rename_all; a field with neither is camelCased.
        check(info[5].kind == .list and std.mem.eql(u8, info[5].wire.text, "labels"), @src().line);
        check(info[6].kind == .optional and info[6].optional == .absent and info[6].has_default and !info[6].nested_optional, @src().line);
        check(info[7].nested_optional and info[7].kind == .optional, @src().line);
        check(info[8].kind == .raw and !info[8].has_default and !info[8].extras, @src().line);
        check(info[9].kind == .hook, @src().line);
        check(info[10].extras and info[10].kind == .optional, @src().line);
        check(!info[5].has_default and info[5].optional == .lenient, @src().line);
    }
    // A field whose default is null has a default (the outer optional is set), and its value is null.
    try std.testing.expect(zerde.reflect.defaultOf(Described, "patch") != null);
    try std.testing.expect(zerde.reflect.defaultOf(Described, "patch").? == null);
    try std.testing.expect(zerde.reflect.defaultOf(Described, "level") == null);
    try std.testing.expectEqual(@as(u8, 1), comptime zerde.reflect.intRange(u8).min + 1);
    try std.testing.expectEqual(@as(i128, 255), comptime zerde.reflect.intRange(u8).max);
    try std.testing.expectEqual(@as(i128, std.math.maxInt(u64)), comptime zerde.reflect.intRange(u64).max);
    try std.testing.expect(zerde.reflect.childOf([]const u16) == u16);
}

test "reflect follows the call site's overrides and renames" {
    const Plain = struct { first_name: []const u8, age: u8 };
    const info = comptime zerde.reflect.fields(Plain, .{ .rename_all = .camelCase, .fields = .{ .age = .{ .key = 7, .max = 120 } } });
    comptime {
        check(std.mem.eql(u8, info[0].wire.text, "firstName"), @src().line);
        check(info[1].wire.integer == 7 and info[1].bounds.max.? == 120, @src().line);
    }
}

test "reflect gives the order a write emits, extras left out" {
    const declaration = comptime zerde.reflect.writeOrder(Described, zerde.cbor, .{}, .{});
    const deterministic = comptime zerde.reflect.writeOrder(Described, zerde.cbor, .{}, .{ .deterministic = true });
    comptime {
        check(declaration.len == 10 and declaration[0] == 0 and declaration[9] == 9, @src().line);
        // Integer keys ascending (0, 1, 2, 3, 4), then the text keys by length, then bytewise.
        check(deterministic.len == 10, @src().line);
        for (0..5) |index| check(deterministic[index] == index, @src().line);
        // Then by length: "meta" (8) and "nick" (6), "patch" (7) and "wired" (9), "labels" (5).
        check(deterministic[5] == 8 and deterministic[6] == 6 and deterministic[7] == 7 and deterministic[8] == 9 and deterministic[9] == 5, @src().line);
    }
}

test "reflect describes unions and enums" {
    const ops = comptime zerde.reflect.variants(Op, .{});
    comptime {
        check(ops.len == 3, @src().line);
        check(ops[0].kind == .none and ops[0].wire.integer == 1 and std.mem.eql(u8, ops[0].name, "ping"), @src().line);
        check(ops[1].kind == .int and ops[1].wire.integer == 2, @src().line);
        check(ops[2].kind == .@"struct" and ops[2].wire.integer == 24, @src().line);
    }
    const names = comptime zerde.reflect.variants(Shape, .{});
    comptime check(names[1].wire == .text and std.mem.eql(u8, names[1].wire.text, "circle"), @src().line);
    const level = comptime zerde.reflect.enumInfo(Level, .{});
    comptime {
        check(level.repr == .integer and level.values.len == 2, @src().line);
        check(level.values[1].value == 9 and std.mem.eql(u8, level.values[1].name, "high"), @src().line);
    }
    comptime check(zerde.reflect.enumInfo(enum { a, b }, .{}).repr == .name, @src().line);
}

/// A generator over the reflection: a TypeScript-like declaration of a struct, built at comptime.
fn describeStruct(comptime T: type) []const u8 {
    comptime {
        var text: []const u8 = "{ ";
        for (zerde.reflect.fields(T, .{})) |field| {
            if (field.extras) continue;
            const name = switch (field.wire) {
                .text => |t| t,
                .integer => |n| std.fmt.comptimePrint("{d}", .{n}),
            };
            const ts = switch (field.kind) {
                .int, .float => "number",
                .text => "string",
                .byte_string, .byte_array => "bytes",
                .list => "array",
                .optional => "maybe",
                else => "other",
            };
            text = text ++ name ++ ": " ++ ts ++ "; ";
        }
        return text ++ "}";
    }
}

test "a generator can be written against the reflection alone" {
    try std.testing.expectEqualStrings("{ 0: bytes; 1: bytes; 2: string; 3: number; 4: other; labels: array; nick: maybe; patch: maybe; meta: other; wired: other; }", comptime describeStruct(Described));
}

test "a JSON encode hook refuses NaN and nests no deeper than 128" {
    const Nan = struct {
        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            _ = self;
            try encoder.writeFloat(std.math.nan(f64));
        }
    };
    const Deep = struct {
        depth: usize,

        pub fn zerdeEncode(self: @This(), encoder: anytype) anyerror!void {
            for (0..self.depth) |_| try encoder.beginArray(1);
            try encoder.writeNull();
            for (0..self.depth) |_| try encoder.endArray();
        }
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.NonFiniteFloat, zerde.serializeWith(zerde.json, &out.writer, Nan{}, .{}, .{}));
    try zerde.serializeWith(zerde.json, &out.writer, Deep{ .depth = 128 }, .{}, .{});
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.serializeWith(zerde.json, &out.writer, Deep{ .depth = 129 }, .{}, .{}));
}

test "what a type holds, with the bounds it gives each value and the levels it opens" {
    const reflect = zerde.reflect;
    const Held = struct {
        items: []const u8,
        rest: ?zerde.cbor.Raw,
        pub const serde = .{ .extras = "rest", .fields = .{ .items = .{ .max_len = 3 } } };
    };
    const Empty = union(enum) { a, b };
    const Some = union(enum) { a, b: u8 };
    comptime {
        const inside = reflect.inside(Held, .either);
        check(inside.len == 2 and inside[0].role == .field and !inside[0].extras and inside[1].extras, @src().line);
        const children = reflect.children(Held, .{}, .{});
        check(children.len == 1 and children[0].bounds.max_len == 3, @src().line);
        const map = reflect.children(zerde.SortedMap([]const u16), .{ .elem = &.{ .max_len = 2 } }, .{});
        check(map.len == 2 and map[0].role == .key and map[0].bounds.isDefault(), @src().line);
        check(map[1].role == .value and map[1].bounds.max_len == 2, @src().line);
        check(reflect.children([]const u16, .{ .elem = &.{ .max = 4 } }, .{})[0].bounds.max.? == 4, @src().line);
        check(reflect.children(?u16, .{ .max = 4 }, .{})[0].bounds.max.? == 4, @src().line);
        check(reflect.inside([4]u8, .either).len == 0 and reflect.inside([]const u8, .either).len == 0, @src().line);
        check(reflect.inside(Some, .either).len == 1 and reflect.inside(Empty, .either).len == 0, @src().line);
        for (.{ []const u16, [2]u16, Held, zerde.SortedMap(u8), Some }) |T| check(reflect.levels(T) == 1, @src().line);
        for (.{ ?[]const u16, []const u8, [4]u8, zerde.ByteString, Empty, u8 }) |T| check(reflect.levels(T) == 0, @src().line);
    }
}

test "a hook ends the walk of its direction alone, and no option behind it is looked at there" {
    // A misspelled option: the walk that comes to it is a compile error.
    const Unread = struct {
        x: u8,
        pub const serde = .{ .rename_al = .camelCase };
    };
    const DecodeHooked = struct {
        unread: Unread,
        pub fn zerdeDecode(_: std.mem.Allocator, _: anytype) !@This() {
            return error.UnexpectedType;
        }
    };
    const EncodeHooked = struct {
        unread: Unread,
        pub fn zerdeEncode(_: @This(), encoder: anytype) !void {
            try encoder.writeNull();
        }
    };
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.json, DecodeHooked, std.testing.allocator, "1"));
    var buffer: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.json, &writer, EncodeHooked{ .unread = .{ .x = 1 } });
    try std.testing.expectEqualStrings("null", writer.buffered());
    comptime {
        check(zerde.reflect.inside(DecodeHooked, .read).len == 0 and zerde.reflect.inside(DecodeHooked, .write).len == 1, @src().line);
        check(zerde.reflect.inside(EncodeHooked, .write).len == 0 and zerde.reflect.inside(EncodeHooked, .read).len == 1, @src().line);
    }
}

test "a general option of a call is a policy for whatever it reaches, used or not" {
    const policy = .{ .bytes = .base64, .rename_all = .camelCase, .omit_null_fields = true, .deny_unknown_fields = true, .field_order = .declaration, .enum_repr = .integer };
    var buffer: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serializeWith(zerde.json, &writer, @as([]const u32, &.{ 1, 2 }), policy, .{});
    try std.testing.expectEqualStrings("[1,2]", writer.buffered());
    try std.testing.expectEqual(@as(u8, 3), try zerde.parseSliceWith(zerde.json, u8, std.testing.allocator, "3", policy, .{}));
}

test "a type with an encode hook takes bytes, whatever its kind, for its encoder" {
    const Key = enum {
        a,
        pub const serde = .{ .bytes = .base64 };
        pub fn zerdeEncode(_: @This(), encoder: anytype) !void {
            try encoder.writeBytes("k");
        }
    };
    var buffer: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.json, &writer, Key.a);
    try std.testing.expectEqualStrings("\"aw==\"", writer.buffered());
}

test "a packed struct that its hook writes is no integer on the wire, so the rules of one do not hold for it" {
    const Hooked = packed struct(usize) {
        n: usize,
        pub const serde = .{ .bytes = .base64 };
        pub fn zerdeEncode(_: @This(), encoder: anytype) !void {
            try encoder.writeBytes("k");
        }
    };
    var buffer: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.json, &writer, Hooked{ .n = 1 });
    try std.testing.expectEqualStrings("\"aw==\"", writer.buffered());
}

test "reflect holds every value of an integer type and of an enum, however wide" {
    const Wide = enum(i256) { low = std.math.minInt(i256), high = std.math.maxInt(i256) };
    const values = comptime zerde.reflect.enumInfo(Wide, .{}).values;
    comptime {
        check(values[0].value == std.math.minInt(i256), @src().line);
        check(values[1].value == std.math.maxInt(i256), @src().line);
        check(zerde.reflect.intRange(u256).max == std.math.maxInt(u256), @src().line);
        check(zerde.reflect.intRange(u256).min == 0, @src().line);
        check(zerde.reflect.intRange(i256).min == std.math.minInt(i256), @src().line);
    }
}
