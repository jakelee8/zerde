//! The bounds and checks that a type or a call declares, and the diagnostics of a refusal.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const writeCbor = support.writeCbor;
const strict = support.strict;
const writeJson = support.writeJson;
const expectJsonText = support.expectJsonText;
const expectCborError = support.expectCborError;
const expectJsonError = support.expectJsonError;
const check = support.check;

// ---- bounds and check ----------------------------------------------------------------------------------

fn BoundedOf(comptime R: type) type {
    return struct {
        name: []const u8,
        blob: zerde.ByteString,
        items: []const u16,
        level: u8,
        note: ?[]const u8 = null,
        low: i64 = 0,
        meta: R,

        pub const serde = .{ .bytes = .string, .fields = .{
            .name = .{ .min_len = 1, .max_len = 4 },
            .blob = .{ .max_len = 3 },
            .items = .{ .min_len = 1, .max_len = 3 },
            .level = .{ .min = 10, .max = 20 },
            .note = .{ .max_len = 2 },
            .low = .{ .min = -5 },
            .meta = .{ .max_len = 4 },
        } };
    };
}

const Bounded = BoundedOf(zerde.cbor.Raw);

const BoundedJson = BoundedOf(zerde.json.Raw);

fn boundedJson(name: []const u8, blob: []const u8, items: []const u8, level: []const u8, extra: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\",\"blob\":\"{s}\",\"items\":{s},\"level\":{s},\"meta\":1{s}}}", .{ name, blob, items, level, extra });
}

test "bounds are enforced on text, bytes, arrays, optionals, raw items and integers" {
    const ok = try boundedJson("abcd", "abc", "[1,2,3]", "20", ",\"note\":\"ab\",\"low\":-5");
    defer allocator.free(ok);
    const parsed = try zerde.json.parseSlice(BoundedJson, allocator, ok);
    zerde.free(allocator, parsed);

    const cases = [_]struct { name: []const u8, blob: []const u8, items: []const u8, level: []const u8, extra: []const u8, err: anyerror }{
        .{ .name = "", .blob = "a", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "abcde", .blob = "a", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "abcd", .items = "[1]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1,2,3,4]", .level = "10", .extra = "", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "9", .extra = "", .err = error.ValueOutOfRange },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "21", .extra = "", .err = error.ValueOutOfRange },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "10", .extra = ",\"note\":\"abc\"", .err = error.LengthOutOfBounds },
        .{ .name = "a", .blob = "a", .items = "[1]", .level = "10", .extra = ",\"low\":-6", .err = error.ValueOutOfRange },
    };
    for (cases) |case| {
        const text = try boundedJson(case.name, case.blob, case.items, case.level, case.extra);
        defer allocator.free(text);
        try expectJsonError(BoundedJson, case.err, text);
    }
    // A null optional has no length to bound; a raw item's own length is bounded.
    const with_null = try boundedJson("a", "a", "[1]", "10", ",\"note\":null");
    defer allocator.free(with_null);
    zerde.free(allocator, try zerde.json.parseSlice(BoundedJson, allocator, with_null));
    try expectJsonError(BoundedJson, error.LengthOutOfBounds, "{\"name\":\"a\",\"blob\":\"a\",\"items\":[1],\"level\":10,\"meta\":12345}");
}

test "bounds in CBOR, and a length is refused before anything is allocated" {
    const a = [_]u8{ 0xa5, 0x64, 'n', 'a', 'm', 'e', 0x61, 'x', 0x64, 'b', 'l', 'o', 'b', 0x41, 0x01, 0x65, 'i', 't', 'e', 'm', 's', 0x81, 0x01, 0x65, 'l', 'e', 'v', 'e', 'l', 0x0a, 0x64, 'm', 'e', 't', 'a', 0x01 };
    zerde.free(allocator, try zerde.cbor.parseSlice(Bounded, allocator, &a));

    // An array that claims 1,000 items, with the bytes to hold them, against a bound of 3.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x99, 0x03, 0xe8 });
    try big.appendNTimes(allocator, 0x01, 1000);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), big.items));
    // Text and bytes too long are refused by the same check.
    const long_text = [_]u8{ 0xa1, 0x64, 'n', 'a', 'm', 'e', 0x65, 'a', 'b', 'c', 'd', 'e' };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), &long_text));
    const long_bytes = [_]u8{ 0xa1, 0x64, 'b', 'l', 'o', 'b', 0x44, 1, 2, 3, 4 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), &long_bytes));
    // An indefinite array is counted as it is read.
    const indefinite = [_]u8{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x9f, 0x01, 0x02, 0x03, 0x04, 0xff };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, allocator, &indefinite));
}

test "bounds can come from the call site, and are not checked on write" {
    const cfg = .{ .fields = .{ .s = .{ .max_len = 2 }, .n = .{ .max = 5 } } };
    const Plain = struct { s: []const u8, n: u8 };
    try expectJsonText("{\"s\":\"abcdef\",\"n\":200}", Plain{ .s = "abcdef", .n = 200 }, cfg, .{});
    const ok = try zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"ab\",\"n\":5}", cfg, .{});
    zerde.free(allocator, ok);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"abc\",\"n\":5}", cfg, .{}));
    try std.testing.expectError(error.ValueOutOfRange, zerde.json.parseSliceWith(Plain, allocator, "{\"s\":\"ab\",\"n\":6}", cfg, .{}));
}

const Range = struct {
    lo: u8,
    label: []const u8,
    hi: u8,

    pub fn check(self: Range) error{Invalid}!void {
        if (self.lo > self.hi) return error.Invalid;
    }
};

test "a struct's check runs after it is read and its error is returned" {
    const ok = try zerde.json.parseSlice(Range, allocator, "{\"lo\":1,\"label\":\"x\",\"hi\":2}");
    zerde.free(allocator, ok);
    try expectJsonError(Range, error.Invalid, "{\"lo\":3,\"label\":\"x\",\"hi\":2}");
    const bad = [_]u8{ 0xa3, 0x62, 'l', 'o', 0x03, 0x65, 'l', 'a', 'b', 'e', 'l', 0x61, 'x', 0x62, 'h', 'i', 0x02 };
    try expectCborError(Range, error.Invalid, &bad);
    // A nested struct is checked too, and the failure leaks nothing (the testing allocator checks).
    const Outer = struct { inner: Range, tag: []const u8 };
    try expectJsonError(Outer, error.Invalid, "{\"tag\":\"t\",\"inner\":{\"lo\":9,\"label\":\"x\",\"hi\":2}}");
}

test "an indefinite array stops growing at its bound, and bin checks too" {
    // 1,000 items in an indefinite array, a bound of 3, and an allocator that fails on its second call:
    // the bound is hit before the list grows again.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, &.{ 0xa1, 0x65, 'i', 't', 'e', 'm', 's', 0x9f });
    try big.appendNTimes(allocator, 0x01, 1000);
    try big.append(allocator, 0xff);
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Bounded, failing.allocator(), big.items));

    // The binary format reads fields in order and runs `check` as well.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.bin.serialize(&out.writer, Range{ .lo = 5, .label = "x", .hi = 1 });
    try std.testing.expectError(error.Invalid, zerde.bin.parseSlice(Range, allocator, out.written()));
}

// ---- every entry point applies the whole read configuration ------------------------------------------------------

const OneA = struct { a: u8 };

test "every CBOR entry point applies mode, limits and refuse_non_finite" {
    // An indefinite map: lenient reads it, strict_mode refuses it.
    const loose = [_]u8{ 0xbf, 0x61, 'a', 0x01, 0xff };
    const strict_mode: zerde.cbor.ReadConfig = .{ .mode = .strict };
    const E = error.NonDeterministicEncoding;
    try std.testing.expectError(E, zerde.cbor.parseSliceWith(OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.cbor.parseSliceAliasedWith(OneA, allocator, &loose, .{}, strict_mode));
    var reader: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.cbor.deserializeWith(OneA, allocator, &reader, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceAliasedWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    try std.testing.expectError(E, zerde.parseSliceOwnedWith(zerde.cbor, OneA, allocator, &loose, .{}, strict_mode));
    var again: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.deserializeWith(zerde.cbor, OneA, allocator, &again, .{}, strict_mode));
    var third: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.deserializeOwnedWith(zerde.cbor, OneA, allocator, &third, .{}, strict_mode));
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(E, zerde.parseSliceWithDiagnostics(zerde.cbor, OneA, allocator, &loose, &diagnostic, .{}, strict_mode));
    try std.testing.expectError(E, zerde.value.parseSliceWith(zerde.cbor, allocator, &loose, strict_mode));
    var fourth: std.Io.Reader = .fixed(&loose);
    try std.testing.expectError(E, zerde.value.deserializeWith(zerde.cbor, allocator, &fourth, strict_mode));
    var pull = try zerde.cbor.pullReader(allocator, &loose, strict_mode);
    defer pull.deinit();
    try std.testing.expectError(E, pull.next());
    // Lenient still reads it, aliased or not.
    try std.testing.expectEqual(@as(u8, 1), (try zerde.cbor.parseSliceAliasedWith(OneA, allocator, &loose, .{}, .{})).a);

    // A limit and a refused NaN apply to the aliased read as to the owned one.
    const nan = [_]u8{ 0xa1, 0x61, 'a', 0xf9, 0x7e, 0x00 };
    try std.testing.expectError(error.NonFiniteFloat, zerde.cbor.parseSliceAliasedWith(struct { a: f64 }, allocator, &nan, .{}, .{ .refuse_non_finite = true }));
    const text = [_]u8{ 0xa1, 0x61, 'a', 0x63, 'x', 'y', 'z' };
    try std.testing.expectError(error.StringTooLong, zerde.cbor.parseSliceAliasedWith(struct { a: []const u8 }, allocator, &text, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceAliasedWith(OneA, allocator, &.{ 0xa1, 0x61, 'a', 0x01 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 1 } }));
    try std.testing.expectError(error.CborNestingTooDeep, zerde.cbor.parseSliceAliasedWith(struct { a: zerde.cbor.Raw }, allocator, &.{ 0xa1, 0x61, 'a', 0x81, 0x01 }, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_depth = 1 } }));
}

test "an array in a map inside a CBOR key counts each of its items once" {
    // {{[1]: 2}: 3} is six items.
    const input = [_]u8{ 0xa1, 0xa1, 0x81, 0x01, 0x02, 0x03 };
    _ = try zerde.cbor.parseSliceWith(struct {}, allocator, &input, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 6 } });
    try std.testing.expectError(error.TooManyItems, zerde.cbor.parseSliceWith(struct {}, allocator, &input, .{}, zerde.cbor.ReadConfig{ .limits = .{ .max_items = 5 } }));
}

test "every JSON entry point applies the limits" {
    const input = "{\"a\":1}";
    const limits = .{ .limits = .{ .max_items = 1 } };
    const E = error.TooManyItems;
    try std.testing.expectError(E, zerde.json.parseSliceWith(OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.json.parseSliceAliasedWith(OneA, allocator, input, .{}, limits));
    var reader: std.Io.Reader = .fixed(input);
    try std.testing.expectError(E, zerde.json.deserializeWith(OneA, allocator, &reader, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceAliasedWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.parseSliceOwnedWith(zerde.json, OneA, allocator, input, .{}, limits));
    try std.testing.expectError(E, zerde.value.parseSliceWith(zerde.json, allocator, input, limits));
    var pull = try zerde.json.pullReader(allocator, input, limits);
    defer pull.deinit();
    var failed = false;
    while (pull.next() catch |err| blk: {
        try std.testing.expectEqual(E, err);
        failed = true;
        break :blk null;
    }) |_| {}
    try std.testing.expect(failed);
    // Depth and string length reach the aliased read too.
    try std.testing.expectError(error.JsonNestingTooDeep, zerde.json.parseSliceAliasedWith(struct { a: zerde.json.Raw }, allocator, "{\"a\":[1]}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_depth = 1 } }));
    try std.testing.expectError(error.StringTooLong, zerde.json.parseSliceAliasedWith(struct { a: []const u8 }, allocator, "{\"a\":\"xyz\"}", .{}, zerde.json.ReadConfig{ .limits = .{ .max_string_len = 2 } }));
    try std.testing.expectEqual(@as(u8, 1), (try zerde.json.parseSliceAliasedWith(OneA, allocator, input, .{}, .{})).a);
}

// ---- bounds on the elements of an array --------------------------------------------------------------------

const Elems = struct {
    keys: []const []const u8,
    spans: []const u16,
    grid: []const []const u16,
    maybe: ?[]const u16 = null,

    pub const serde = .{ .fields = .{
        .keys = .{ .max_len = 3, .elem = .{ .min_len = 1, .max_len = 4 } },
        .spans = .{ .elem = .{ .min = 1, .max = 100 } },
        .grid = .{ .max_len = 2, .elem = .{ .max_len = 2, .elem = .{ .max = 9 } } },
        .maybe = .{ .elem = .{ .max = 5 } },
    } };
};

fn expectElems(comptime format: type, comptime encode: anytype, comptime err: ?anyerror, value: Elems) !void {
    var out = try encode(value, .{}, .{});
    defer out.deinit();
    if (err) |expected| {
        try std.testing.expectError(expected, format.parseSlice(Elems, allocator, out.written()));
    } else {
        const parsed = try format.parseSlice(Elems, allocator, out.written());
        zerde.free(allocator, parsed);
    }
}

test "bounds on elements are checked for every element, in both formats" {
    const ok = Elems{ .keys = &.{ "a", "abcd" }, .spans = &.{ 1, 100 }, .grid = &.{ &.{ 1, 9 }, &.{} }, .maybe = &.{ 5, 0 } };
    inline for (.{ .{ zerde.cbor, writeCbor }, .{ zerde.json, writeJson } }) |pair| {
        try expectElems(pair[0], pair[1], null, ok);
        var bad = ok;
        bad.keys = &.{ "a", "abcde" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.keys = &.{ "a", "" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.keys = &.{ "a", "b", "c", "d" };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.spans = &.{ 1, 0 };
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.spans = &.{ 101, 5 };
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.grid = &.{ &.{ 1, 2, 3 }, &.{} };
        try expectElems(pair[0], pair[1], error.LengthOutOfBounds, bad);
        bad = ok;
        bad.grid = &.{&.{10}};
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.maybe = &.{6};
        try expectElems(pair[0], pair[1], error.ValueOutOfRange, bad);
        bad = ok;
        bad.maybe = null;
        try expectElems(pair[0], pair[1], null, bad);
    }
}

test "an element bound stops an oversized element before it is joined or allocated" {
    const Capped = struct {
        keys: []const []const u8,
        pub const serde = .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } };
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x64, 'k', 'e', 'y', 's', 0x81, 0x7f });
    for (0..64) |_| try input.appendSlice(allocator, &.{ 0x64, 'a', 'b', 'c', 'd' });
    try input.append(allocator, 0xff);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    try std.testing.expectError(error.LengthOutOfBounds, zerde.cbor.parseSlice(Capped, failing.allocator(), input.items));
    try std.testing.expect(failing.allocated_bytes <= 32);
    // The call site can bound the elements too, and a read without bounds is unaffected.
    const Plain = struct { keys: []const []const u8 };
    try std.testing.expectError(error.LengthOutOfBounds, zerde.json.parseSliceWith(Plain, allocator, "{\"keys\":[\"abc\"]}", .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } }, .{}));
    const free = try zerde.json.parseSlice(Plain, allocator, "{\"keys\":[\"abc\"]}");
    zerde.free(allocator, free);
    // A struct check still runs after element bounds, and reflection reports them.
    const info = comptime zerde.reflect.fields(Elems, .{});
    try std.testing.expect(info[0].bounds.elem.?.max_len == 4);
    try std.testing.expect(info[2].bounds.elem.?.elem.?.max.? == 9);
    try std.testing.expect(info[3].bounds.elem.?.max.? == 5);
}

test "element bounds also apply in formats that state a length without a closing check" {
    const Short = struct {
        keys: []const []const u8,
        pub const serde = .{ .fields = .{ .keys = .{ .elem = .{ .max_len = 2 } } } };
    };
    inline for (.{ zerde.bson, zerde.msgpack, zerde.yaml, zerde.toml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, Short{ .keys = &.{ "ab", "c" } }, .{}, .{});
        const ok = try Format.parseSlice(Short, allocator, out.written());
        zerde.free(allocator, ok);
        out.clearRetainingCapacity();
        try zerde.serializeWith(Format, &out.writer, Short{ .keys = &.{ "ab", "cde" } }, .{}, .{});
        try std.testing.expectError(error.LengthOutOfBounds, Format.parseSlice(Short, allocator, out.written()));
    }
}

// Diagnostics

/// Parses `input` with diagnostics, expects `expected_err`, and compares the formatted diagnostic with `expected_text`.
fn expectDiagnostic(comptime Format: type, comptime T: type, input: []const u8, comptime serde_cfg: anytype, comptime format_cfg: anytype, expected_err: anyerror, expected_text: []const u8) !zerde.Diagnostic {
    var d: zerde.Diagnostic = .{};
    const err = if (zerde.parseSliceWithDiagnostics(Format, T, allocator, input, &d, serde_cfg, format_cfg)) |_| return error.TestUnexpectedSuccess else |err| err;
    try std.testing.expectEqual(expected_err, err);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try d.format(&out.writer, err);
    try std.testing.expectEqualStrings(expected_text, out.written());
    return d;
}

const DenyA = struct {
    a: u32,
    pub const serde = .{ .deny_unknown_fields = true };
};

fn NestedList(comptime n: usize) type {
    return if (n == 0) u32 else []const NestedList(n - 1);
}

test "a JSON diagnostic names an integer field given a float" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":1.5}", .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 5, line 1, column 6): expected integer, found float");
}

test "a JSON diagnostic points at the failing value's first byte, past whitespace" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\n  \"a\": true\n}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 9, line 2, column 8): expected integer, found bool");
}

test "a JSON diagnostic names a missing field of a nested struct" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32, b: struct { c: u32, d: u32 } }, "{\"a\":1,\"b\":{\"c\":2}}", .{}, .{}, error.MissingField, "MissingField at root.b (offset 18, line 1, column 19): missing field \"d\"");
}

test "a JSON diagnostic names an unknown field's key" {
    _ = try expectDiagnostic(zerde.json, DenyA, "{\"a\":1,\"zz\":2}", .{}, .{}, error.UnknownField, "UnknownField (offset 12, line 1, column 13): unknown field \"zz\"");
}

test "a JSON diagnostic names a duplicate field" {
    _ = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":1,\"a\":2}", .{}, .{}, error.DuplicateField, "DuplicateField (offset 11, line 1, column 12): duplicate field \"a\"");
}

test "a JSON diagnostic names a field that refuses null" {
    _ = try expectDiagnostic(zerde.json, struct { x: ?u32 }, "{\"x\":null}", .{ .fields = .{ .x = .{ .optional = .absent } } }, .{}, error.UnexpectedType, "UnexpectedType at root.x (offset 5, line 1, column 6): expected integer, found null");
}

test "a JSON diagnostic gives an element's own length bound" {
    _ = try expectDiagnostic(zerde.json, struct { xs: []const []const u8 }, "{\"xs\":[\"abc\"]}", .{ .fields = .{ .xs = .{ .max_len = 10, .elem = .{ .max_len = 2 } } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.xs[0] (offset 7, line 1, column 8): length must be at most 2");
}

test "a JSON diagnostic gives a field's maximum length" {
    _ = try expectDiagnostic(zerde.json, struct { name: []const u8 }, "{\"name\":\"abcd\"}", .{ .fields = .{ .name = .{ .max_len = 3 } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.name (offset 8, line 1, column 9): length must be at most 3");
}

test "a JSON diagnostic gives an integer type's range on overflow" {
    _ = try expectDiagnostic(zerde.json, struct { n: u8 }, "{\"n\":300}", .{}, .{}, error.IntegerOverflow, "IntegerOverflow at root.n (offset 5, line 1, column 6): value must be within [0, 255]");
}

test "a JSON diagnostic gives a field's maximum value" {
    _ = try expectDiagnostic(zerde.json, struct { n: u32 }, "{\"n\":20}", .{ .fields = .{ .n = .{ .max = 10 } } }, .{}, error.ValueOutOfRange, "ValueOutOfRange at root.n (offset 5, line 1, column 6): value must be at most 10");
}

test "a JSON syntax error is not reported as a kind mismatch" {
    const d = try expectDiagnostic(zerde.json, []const u32, "[1 2]", .{}, .{}, error.UnexpectedToken, "UnexpectedToken (offset 4, line 1, column 5)");
    try std.testing.expect(d.detail == .none);
}

/// `text` `n` times over, at compile time.
fn times(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    comptime var out: [text.len * n]u8 = undefined;
    inline for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    const final = out;
    return &final;
}

test "a JSON diagnostic keeps the innermost 64 path segments" {
    @setEvalBranchQuota(100_000);
    const input = times("[", 70) ++ "\"x\"" ++ times("]", 70);
    _ = try expectDiagnostic(zerde.json, NestedList(70), input, .{}, .{}, error.InvalidNumber, "InvalidNumber at root[...]" ++ times("[0]", 64) ++ " (offset 70, line 1, column 71): expected integer, found string");
}

test "a JSON diagnostic keeps the first 64 bytes of a long unknown key" {
    _ = try expectDiagnostic(zerde.json, DenyA, "{\"" ++ times("k", 70) ++ "\":1}", .{}, .{}, error.UnknownField, "UnknownField (offset 74, line 1, column 75): unknown field \"" ++ times("k", 64) ++ "...\"");
}

test "a JSON diagnostic gives a field's minimum length" {
    _ = try expectDiagnostic(zerde.json, struct { name: []const u8 }, "{\"name\":\"a\"}", .{ .fields = .{ .name = .{ .min_len = 2 } } }, .{}, error.LengthOutOfBounds, "LengthOutOfBounds at root.name (offset 8, line 1, column 9): length must be at least 2");
}

test "a JSON diagnostic gives a field's value range" {
    _ = try expectDiagnostic(zerde.json, struct { n: u32 }, "{\"n\":20}", .{ .fields = .{ .n = .{ .min = 1, .max = 10 } } }, .{}, error.ValueOutOfRange, "ValueOutOfRange at root.n (offset 5, line 1, column 6): value must be within [1, 10]");
}

test "a malformed JSON token has no kind" {
    const d = try expectDiagnostic(zerde.json, struct { a: u32 }, "{\"a\":nope}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 5, line 1, column 6)");
    try std.testing.expect(d.detail == .none);
}

test "a JSON diagnostic names a union variant's payload" {
    _ = try expectDiagnostic(zerde.json, union(enum) { a: u32 }, "{\"a\":\"x\"}", .{}, .{}, error.InvalidNumber, "InvalidNumber at root.a (offset 5, line 1, column 6): expected integer, found string");
}

test "a CBOR diagnostic names an integer field given text" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0x61, 0x78 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found string");
}

test "a CBOR diagnostic names an array element" {
    _ = try expectDiagnostic(zerde.cbor, struct { xs: []const bool }, &.{ 0xa1, 0x62, 0x78, 0x73, 0x82, 0xf5, 0x01 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.xs[1] (offset 6): expected bool, found integer");
}

test "a CBOR diagnostic expects bytes for a byte array" {
    _ = try expectDiagnostic(zerde.cbor, struct { d: [4]u8 }, &.{ 0xa1, 0x61, 0x64, 0x64, 0x61, 0x62, 0x63, 0x64 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.d (offset 3): expected bytes, found string");
}

test "a CBOR diagnostic reads through the self-described tag" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xd9, 0xd9, 0xf7, 0x61, 0x78 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found string");
}

test "a CBOR diagnostic names a float" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xf9, 0x3e, 0x00 }, .{}, .{}, error.UnexpectedType, "UnexpectedType at root.a (offset 3): expected integer, found float");
}

test "a CBOR diagnostic names a tag" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xc1, 0x00 }, .{}, .{}, error.UnexpectedTag, "UnexpectedTag at root.a (offset 3): expected integer, found tag");
}

test "a CBOR unknown key that is not text has no text" {
    _ = try expectDiagnostic(zerde.cbor, DenyA, &.{ 0xa1, 0x01, 0x00 }, .{}, .{}, error.UnknownField, "UnknownField (offset 2): unknown field");
}

const strict_cbor: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };

const merge_serde = .{ .declared_in_order = true, .deny_unknown_fields = true };

test "a strict CBOR merge walk names a missing field" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32, b: u32 }, &.{ 0xa1, 0x61, 0x61, 0x01 }, merge_serde, strict_cbor, error.MissingField, "MissingField (offset 4): missing field \"b\"");
}

test "a strict CBOR merge walk names an unknown field" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32, b: u32 }, &.{ 0xa2, 0x61, 0x61, 0x01, 0x61, 0x63, 0x02 }, merge_serde, strict_cbor, error.UnknownField, "UnknownField (offset 6): unknown field \"c\"");
}

test "a strict CBOR diagnostic names the self-described tag it refuses" {
    _ = try expectDiagnostic(zerde.cbor, struct { a: u32 }, &.{ 0xa1, 0x61, 0x61, 0xd9, 0xd9, 0xf7, 0x61, 0x78 }, .{}, strict_cbor, error.UnexpectedTag, "UnexpectedTag at root.a (offset 3): expected integer, found tag");
}

test "a strict CBOR tag on a nested key is not the value's own" {
    const d = try expectDiagnostic(zerde.cbor, struct { a: struct { b: u32 } }, &.{ 0xa1, 0x61, 0x61, 0xa1, 0xc1, 0x61, 0x62, 0x01 }, .{}, strict_cbor, error.UnexpectedTag, "UnexpectedTag at root.a (offset 5)");
    try std.testing.expect(d.detail == .none);
}

test "a bound holds at the edges of a type wider than i128" {
    const Wide = struct {
        a: u128,
        b: i200,
        c: u256,
        list: []const u256,
        pub const serde = .{ .fields = .{
            .a = .{ .min = std.math.maxInt(u128) - 1, .max = std.math.maxInt(u128) - 1 },
            .b = .{ .min = std.math.minInt(i200) + 1, .max = std.math.maxInt(i200) - 1 },
            .c = .{ .max = std.math.maxInt(u256) - 1 },
            .list = .{ .elem = .{ .min = std.math.maxInt(u256) } },
        } };
    };
    const inside: Wide = .{ .a = std.math.maxInt(u128) - 1, .b = std.math.minInt(i200) + 1, .c = std.math.maxInt(u256) - 1, .list = &.{std.math.maxInt(u256)} };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.json.serialize(&out.writer, inside);
    const got = try zerde.json.parseSlice(Wide, allocator, out.written());
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(inside, got);

    var edges = inside;
    edges.b = std.math.maxInt(i200) - 1;
    try expectWide(Wide, edges, null);
    edges = inside;
    edges.a = std.math.maxInt(u128) - 2;
    try expectWide(Wide, edges, error.ValueOutOfRange);
    edges.a = std.math.maxInt(u128);
    try expectWide(Wide, edges, error.ValueOutOfRange);
    edges = inside;
    edges.b = std.math.minInt(i200);
    try expectWide(Wide, edges, error.ValueOutOfRange);
    edges.b = std.math.maxInt(i200);
    try expectWide(Wide, edges, error.ValueOutOfRange);
    edges = inside;
    edges.c = std.math.maxInt(u256);
    try expectWide(Wide, edges, error.ValueOutOfRange);
    edges = inside;
    edges.list = &.{std.math.maxInt(u256) - 1};
    try expectWide(Wide, edges, error.ValueOutOfRange);

    // A diagnostic holds limits as `i128`: one limit that does not fit leaves both out, and both that fit are named.
    var diagnostic: zerde.Diagnostic = .{};
    const Half = struct {
        v: u256,
        pub const serde = .{ .fields = .{ .v = .{ .min = 5, .max = std.math.maxInt(u256) - 1 } } };
    };
    try std.testing.expectError(error.ValueOutOfRange, zerde.parseSliceWithDiagnostics(zerde.json, Half, allocator, "{\"v\":1}", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?i128, null), diagnostic.detail.value_out_of_range.min);
    try std.testing.expectEqual(@as(?i128, null), diagnostic.detail.value_out_of_range.max);
    const Low = struct {
        v: u256,
        pub const serde = .{ .fields = .{ .v = .{ .min = std.math.maxInt(u128) } } };
    };
    try std.testing.expectError(error.ValueOutOfRange, zerde.parseSliceWithDiagnostics(zerde.json, Low, allocator, "{\"v\":1}", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?i128, null), diagnostic.detail.value_out_of_range.min);
    const Below = struct {
        v: i200,
        pub const serde = .{ .fields = .{ .v = .{ .min = std.math.minInt(i200) + 1, .max = 5 } } };
    };
    try std.testing.expectError(error.ValueOutOfRange, zerde.parseSliceWithDiagnostics(zerde.json, Below, allocator, "{\"v\":9}", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?i128, null), diagnostic.detail.value_out_of_range.max);
    const Fits = struct {
        v: u256,
        pub const serde = .{ .fields = .{ .v = .{ .min = 5 } } };
    };
    try std.testing.expectError(error.ValueOutOfRange, zerde.parseSliceWithDiagnostics(zerde.json, Fits, allocator, "{\"v\":1}", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?i128, 5), diagnostic.detail.value_out_of_range.min);
    try std.testing.expectEqual(@as(?i128, null), diagnostic.detail.value_out_of_range.max);
}

fn expectWide(comptime T: type, value: T, refusal: ?anyerror) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.json.serialize(&out.writer, value);
    const read = zerde.json.parseSlice(T, allocator, out.written());
    if (refusal) |expected| return std.testing.expectError(expected, read);
    const got = try read;
    defer zerde.free(allocator, got);
    try std.testing.expectEqualDeep(value, got);
}
