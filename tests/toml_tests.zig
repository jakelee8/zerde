//! TOML 1.1: what may add to a table, inline tables, and the forms of a string.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const expectDocument = support.expectDocument;
const expectDocumentError = support.expectDocumentError;

test "what may add to a TOML table depends on how the table was made" {
    const Maker = struct { text: []const u8, named: ?[]const u8 = null, passed: ?[]const u8 = null, extended: ?[]const u8 = null };
    // Each makes the table `p.t` and leaves `p` as the current table.
    for ([_]Maker{
        // Implicit: a longer header went through it.
        .{ .text = "[p.t.z]\n[p]\n", .named = "{\"z\":{}}", .passed = "{\"z\":{},\"n\":{}}", .extended = "{\"z\":{},\"n\":1}" },
        .{ .text = "[p]\nt.z = 0\n", .passed = "{\"z\":0,\"n\":{}}", .extended = "{\"z\":0,\"n\":1}" },
        .{ .text = "[p.t]\n[p]\n", .passed = "{\"n\":{}}" },
        .{ .text = "[p]\nt = { z = 0 }\n" },
        // An implicit table that a dotted key extended, or a header named, is no longer implicit.
        .{ .text = "[p.t.z]\n[p]\nt.y = 2\n", .passed = "{\"z\":{},\"y\":2,\"n\":{}}", .extended = "{\"z\":{},\"y\":2,\"n\":1}" },
        .{ .text = "[p.t.z]\n[p.t]\n[p]\n", .passed = "{\"z\":{},\"n\":{}}" },
    }) |maker| {
        for ([_][]const u8{ "[p.t]\n", "[p.t.n]\n", "t.n = 1\n" }, [_]?[]const u8{ maker.named, maker.passed, maker.extended }) |adder, expected| {
            const text = try std.mem.concat(allocator, u8, &.{ maker.text, adder });
            defer allocator.free(text);
            const table = expected orelse {
                try expectDocumentError(zerde.toml, error.DuplicateField, text);
                continue;
            };
            const json = try std.fmt.allocPrint(allocator, "{{\"p\":{{\"t\":{s}}}}}", .{table});
            defer allocator.free(json);
            try expectDocument(zerde.toml, text, json);
        }
    }
    // The last table of an array stands for the array, and an array of inline tables is whole.
    try expectDocumentError(zerde.toml, error.DuplicateField, "t = [{}]\n[[t]]\n");
    try expectDocumentError(zerde.toml, error.DuplicateField, "t = [{}]\n[t.n]\n");
    try expectDocumentError(zerde.toml, error.DuplicateField, "t = [{}]\n[[t.n]]\n");
    // A table is no array of tables.
    for ([_][]const u8{ "[t.z]\n", "t.z = 0\n", "[t]\n", "t = {}\n" }) |maker| {
        const text = try std.mem.concat(allocator, u8, &.{ maker, "[[t]]\n" });
        defer allocator.free(text);
        try expectDocumentError(zerde.toml, error.UnexpectedType, text);
    }
}

test "TOML reads inline tables, over several lines and with a comma at the end" {
    try expectDocument(zerde.toml, "a = {}\nb = { }\nc = {x=1}\n", "{\"a\":{},\"b\":{},\"c\":{\"x\":1}}");
    try expectDocument(zerde.toml, "a = { # one\n  x = 1 # two\n  , y = [\n {},\r\n],\n\n}\n", "{\"a\":{\"x\":1,\"y\":[{}]}}");
    try expectDocument(zerde.toml, "a = { b.c = 1, b.d = { e = 2 }, 'f' = 3 }\n", "{\"a\":{\"b\":{\"c\":1,\"d\":{\"e\":2}},\"f\":3}}");
    // The keys of a value are read while the key of the value waits.
    try expectDocument(zerde.toml, "one.two = { three.four.five = { six = 1 }, seven = 2 }\n", "{\"one\":{\"two\":{\"three\":{\"four\":{\"five\":{\"six\":1}}},\"seven\":2}}}");
    try expectDocumentError(zerde.toml, error.DuplicateField, "a = { x = 1, x = 2 }\n");
    try expectDocumentError(zerde.toml, error.DuplicateField, "a = { b = {}, b.c = 1 }\n");
    try expectDocumentError(zerde.toml, error.InvalidBareKey, "a = {,}\n");
    try expectDocumentError(zerde.toml, error.InvalidBareKey, "a = { x = 1,, }\n");
    try expectDocumentError(zerde.toml, error.UnexpectedToken, "a = { x = 1 y = 2 }\n");
    try expectDocumentError(zerde.toml, error.UnexpectedToken, "a = { x = 1 ]\n");
    try expectDocumentError(zerde.toml, error.UnexpectedToken, "a = { x\n= 1 }\n");
    try expectDocumentError(zerde.toml, error.TrailingCharacters, "a = {} b = 1\n");
    for ([_][]const u8{ "a = {", "a = { x", "a = { x = 1", "a = { x = 1,", "a = { x = 1, # c" }) |text| {
        try expectDocumentError(zerde.toml, if (std.mem.endsWith(u8, text, "x")) error.UnexpectedToken else error.UnexpectedEndOfInput, text);
    }
    // Members of a declared struct.
    const Point = struct { x: u8, y: ?u8 };
    const doc = try zerde.parseSlice(zerde.toml, struct { p: Point, list: [2]Point }, allocator, "p = { x = 1 }\nlist = [{ y = 2, x = 3 }, { x = 4 }]\n");
    try std.testing.expectEqual(Point{ .x = 1, .y = null }, doc.p);
    try std.testing.expectEqual([2]Point{ .{ .x = 3, .y = 2 }, .{ .x = 4, .y = null } }, doc.list);
}

test "TOML bounds the nesting of inline tables and arrays, also in a value that no field takes" {
    for ([_][2][]const u8{ .{ "{a=", "}" }, .{ "[", "]" }, .{ "[{a=", "}]" } }) |bracket| {
        for ([_]usize{ 128, 129 }) |levels| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            try text.appendSlice(allocator, "a = ");
            const each = std.mem.count(u8, bracket[1], "}") + std.mem.count(u8, bracket[1], "]");
            const pairs = levels / each;
            for (0..pairs) |_| try text.appendSlice(allocator, bracket[0]);
            // An odd level is one array more.
            if (levels % each == 1) try text.append(allocator, '[');
            try text.append(allocator, '1');
            if (levels % each == 1) try text.append(allocator, ']');
            for (0..pairs) |_| try text.appendSlice(allocator, bracket[1]);
            const result = zerde.parseSlice(zerde.toml, struct {}, allocator, text.items);
            if (levels == 128) _ = try result else try std.testing.expectError(error.TomlNestingTooDeep, result);
        }
    }
}

test "TOML reads the four forms of a string" {
    for ([_][2][]const u8{
        .{ "''", "" },
        .{ "'C:\\x\t\"y\"'", "C:\\x\t\"y\"" },
        .{ "\"\\e[0m\\x41\\xe9\"", "\x1b[0mA\u{e9}" },
        .{ "\"\"\"\"\"\"", "" },
        .{ "''''''", "" },
        .{ "\"\"\"\na\nb\r\n\"\"\"", "a\nb\r\n" },
        .{ "'''\r\n\\a\n'''", "\\a\n" },
        .{ "\"\"\"\n\n\"\"\"", "\n" },
        // One or two quotes may stand before the three that close the string, and within it.
        .{ "\"\"\"a\"\"b\"\"\"\"", "a\"\"b\"" },
        .{ "\"\"\"a\"\"\"\"\"", "a\"\"" },
        .{ "'''''a'''''", "''a''" },
        .{ "\"\"\"\\\"\"\"\"", "\"" },
        // A backslash at the end of a line takes the space up to the next character.
        .{ "\"\"\"a \\\n   b\"\"\"", "a b" },
        .{ "\"\"\"a\\  \r\n\n \t b\\\n\"\"\"", "ab" },
        .{ "\"\"\"\\\n  a\"\"\"", "a" },
        .{ "\"\"\"\\\\\n\"\"\"", "\\\n" },
    }) |case| {
        const text = try std.mem.concat(allocator, u8, &.{ "a = ", case[0], " # c\n" });
        defer allocator.free(text);
        const doc = zerde.parseSlice(zerde.toml, struct { a: []const u8 }, allocator, text) catch |err| {
            std.debug.print("refused with {s}: {f}\n", .{ @errorName(err), std.zig.fmtString(text) });
            return err;
        };
        defer zerde.free(allocator, doc);
        try std.testing.expectEqualStrings(case[1], doc.a);
    }
    for ([_]struct { []const u8, anyerror }{
        .{ "'a", error.UnexpectedEndOfInput },
        .{ "'a\nb'", error.InvalidStringCharacter },
        .{ "'\x01'", error.InvalidStringCharacter },
        .{ "\"\"\"a\"\"", error.UnexpectedEndOfInput },
        .{ "'''a", error.UnexpectedEndOfInput },
        .{ "\"\"\"a\"\"\"\"\"\"", error.TrailingCharacters },
        .{ "\"\"\"a\rb\"\"\"", error.InvalidStringCharacter },
        .{ "'''\r'''", error.InvalidStringCharacter },
        .{ "\"\"\"\x7f\"\"\"", error.InvalidStringCharacter },
        .{ "\"\"\"a\\ b\"\"\"", error.InvalidStringEscape },
        .{ "\"\"\"a\\\r\"\"\"", error.InvalidStringCharacter },
        .{ "\"a\\\n\"", error.InvalidStringEscape },
        .{ "\"\\x4\"", error.InvalidUnicodeEscape },
    }) |case| {
        const text = try std.mem.concat(allocator, u8, &.{ "a = ", case[0], "\n" });
        defer allocator.free(text);
        try expectDocumentError(zerde.toml, case[1], std.mem.trimEnd(u8, text, "\n"));
    }
    try expectDocument(zerde.toml, "'a.b'.\"c\" = 1\n['x y']\n'' = 2\n", "{\"a.b\":{\"c\":1},\"x y\":{\"\":2}}");
    // No key takes more than one line.
    try expectDocumentError(zerde.toml, error.UnexpectedToken, "\"\"\"a\"\"\" = 1\n");
    try expectDocumentError(zerde.toml, error.UnexpectedToken, "'''a''' = 1\n");
    try expectDocument(zerde.toml, "\u{feff}a = 1\n", "{\"a\":1}");
    try expectDocumentError(zerde.toml, error.InvalidBareKey, "a = 1\n\u{feff}b = 1\n");
}

test "an aliased TOML read borrows a string without an escape, in every form" {
    const text = "a = 'one'\nb = \"\"\"\ntwo\n\"\"\"\nc = '''three'''\n";
    const doc = try zerde.parseSliceAliased(zerde.toml, struct { a: []const u8, b: []const u8, c: []const u8 }, allocator, text);
    inline for (.{ doc.a, doc.b, doc.c }, .{ "one", "two\n", "three" }) |got, expected| {
        try std.testing.expectEqualStrings(expected, got);
        try std.testing.expect(@intFromPtr(got.ptr) >= @intFromPtr(text) and @intFromPtr(got.ptr) < @intFromPtr(text) + text.len);
    }
}

test "a typed TOML write puts a list of lists of structs inline" {
    const Leaf = struct { v: f64 };
    const Row = struct { x: u8, note: ?[]const u8 = null, leaf: ?Leaf = null, leaves: []const Leaf = &.{}, blob: zerde.ByteString = .{ .bytes = "" } };
    const Empty = struct { x: ?u8 = null };
    const Grid = struct { t: Leaf, rows: []const []const Row, cube: [1][1][]const Leaf, some: ?[]const ?[]const Empty };
    const grid: Grid = .{
        .t = .{ .v = 0 },
        .rows = &.{ &.{ .{ .x = 1, .leaf = .{ .v = 2 }, .leaves = &.{ .{ .v = 3 }, .{ .v = 4 } } }, .{ .x = 5, .note = "n" } }, &.{} },
        .cube = .{.{&.{.{ .v = 6 }}}},
        .some = &.{&.{.{}}},
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.toml, &out.writer, grid, .{ .omit_null_fields = true }, .{});
    try std.testing.expectEqualStrings(
        \\rows = [[{ x = 1, leaf = { v = 2.0 }, leaves = [{ v = 3.0 }, { v = 4.0 }], blob = "" }, { x = 5, note = "n", leaves = [], blob = "" }], []]
        \\cube = [[[{ v = 6.0 }]]]
        \\some = [[{}]]
        \\
        \\[t]
        \\v = 0.0
        \\
    , out.written());
    const back = try zerde.parseSlice(zerde.toml, Grid, allocator, out.written());
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(grid, back);
    // Without the option, a null inside is refused as elsewhere.
    try std.testing.expectError(error.TomlNullUnsupported, zerde.serialize(zerde.toml, &out.writer, grid));
}

test "what stands behind a number does not make it a date" {
    const T = struct { a: u8, t: ?struct { a: u8 } = null };
    for ([_][]const u8{ "a = 1#: note", "a = 1 #1-2", "a = 1\n42-b = 2", "a = 1\nt = {a=1,23-x=2}" }) |input| {
        const got = try zerde.toml.parseSlice(T, std.testing.allocator, input);
        try std.testing.expectEqual(@as(u8, 1), got.a);
    }
}

test "a number that goes on as no number does is refused as one, unless it starts a date or a time" {
    const T = struct { a: u8 = 0 };
    for ([_][]const u8{ "a = 12-3", "a = 123:4", "a = +2026-12-24", "a = -07:32", "a = +07:32", "a = 07", "a = 1-1" }) |input| {
        try std.testing.expectError(error.TrailingCharacters, zerde.toml.parseSlice(T, std.testing.allocator, input));
    }
}

test "a TOML float takes an upper-case exponent behind a fraction" {
    const got = try zerde.toml.parseSlice(struct { a: f64 }, std.testing.allocator, "a = 1.5E3");
    try std.testing.expectEqual(@as(f64, 1500), got.a);
}

test "an array of no structs is written inline, in a table and in an inline one" {
    const Item = struct { a: u8 };
    const Holder = struct { x: [0]Item, b: u8 };
    const Choice = union(enum) { held: Holder, none };
    const Doc = struct { x: [0]Item, p: *const [0]Item, l: []const []const Holder, u: Choice };
    const holder: Holder = .{ .x = .{}, .b = 1 };
    const doc: Doc = .{ .x = .{}, .p = &.{}, .l = &.{&.{holder}}, .u = .{ .held = holder } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, doc);
    try std.testing.expectEqualStrings("x = []\np = []\nl = [[{ x = [], b = 1 }]]\nu = { held = { x = [], b = 1 } }\n", out.written());
    const again = try zerde.parseSlice(zerde.toml, Doc, allocator, out.written());
    defer zerde.free(allocator, again);
    try std.testing.expectEqualDeep(doc, again);
}

test "a member that may hold something else than a null is written, and a default stands for one that cannot" {
    const Nothing = union(enum) {
        nothing,
        pub const serde = .{ .union_repr = .untagged };
    };
    // The value decides for a variant and for the items of a list.
    const Choice = union(enum) { empty: Nothing, number: u8 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, struct { c: Choice, l: []const Nothing }{ .c = .{ .number = 1 }, .l = &.{} });
    try std.testing.expectEqualStrings("c = { number = 1 }\nl = []\n", out.written());
    const read = try zerde.parseSlice(zerde.toml, struct { x: Nothing = .nothing }, allocator, "");
    try std.testing.expectEqual(Nothing.nothing, read.x);
}
