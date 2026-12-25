//! What the TOML, YAML and ZON readers accept.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const expectWritesBack = support.expectWritesBack;
const expectAnyError = support.expectAnyError;
const moving_allocator = support.moving_allocator;
const pieceRepeated = support.pieceRepeated;
const expectDocument = support.expectDocument;
const expectDocumentError = support.expectDocumentError;

// ---- ZON: nesting, text and numbers of untrusted documents -----------------------------------------------------------------------

test "a ZON document is refused before its nesting reaches the stack of Zig's parser" {
    const pieces = .{ ".{", "-", "- ", "!", "?", "&", "*", "[]", "(", "try ", "if(1) ", "fn()", "x[", "a(", "1+(", "~", "{", "x.{", "for(x) ", "while(x) ", "comptime ", "return ", "switch(", "asm(", "1 orelse (", "a,(", "|a", ".{.a=", "union{a:", "error{", "@a(", "x:{", "nosuspend " };
    inline for (pieces) |piece| {
        const input = try pieceRepeated(piece, 250_000);
        defer allocator.free(input);
        try expectAnyError(zerde.value.parseSlice(zerde.zon, allocator, input));
    }
    inline for (.{ .{ 127, null }, .{ 128, null }, .{ 129, error.ZonNestingTooDeep } }) |case| {
        const open = try pieceRepeated(".{", case[0]);
        defer allocator.free(open);
        const close = try pieceRepeated("}", case[0]);
        defer allocator.free(close);
        const input = try std.mem.concat(allocator, u8, &.{ open, close });
        defer allocator.free(input);
        if (@as(?anyerror, case[1])) |expected| {
            var diagnostic: zerde.Diagnostic = .{};
            try std.testing.expectError(expected, zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, input, &diagnostic, .{}, .{}));
            try std.testing.expectEqual(@as(?usize, 257), diagnostic.location.offset);
            try std.testing.expectEqual(@as(?usize, 258), diagnostic.location.column);
        } else {
            var value = try zerde.value.parseSlice(zerde.zon, allocator, input);
            value.deinit(allocator);
        }
    }
    // Breadth is no depth: negative numbers, siblings and comments of any count.
    const wide = try pieceRepeated("-1, .{ -2.5 }, .a,\n// c\n", 1000);
    defer allocator.free(wide);
    const input = try std.mem.concat(allocator, u8, &.{ ".{", wide, "}" });
    defer allocator.free(input);
    var value = try zerde.value.parseSlice(zerde.zon, allocator, input);
    defer value.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3000), value.array.len);
}

test "a ZON number literal is held to 16 KiB, in a skipped member too, before Zig's parser reads it" {
    inline for (.{ .{ 16 * 1024, {} }, .{ 16 * 1024 + 1, error.InvalidNumber } }) |case| {
        const digits = try pieceRepeated("9", case[0]);
        defer allocator.free(digits);
        const input = try std.mem.concat(allocator, u8, &.{ ".{ .a = -", digits, " }" });
        defer allocator.free(input);
        var diagnostic: zerde.Diagnostic = .{};
        const read = zerde.parseSliceWithDiagnostics(zerde.zon, struct {}, allocator, input, &diagnostic, .{}, .{});
        if (@TypeOf(case[1]) == void) {
            _ = try read;
        } else {
            try std.testing.expectError(case[1], read);
            try std.testing.expectEqual(@as(?usize, 9), diagnostic.location.offset);
        }
    }
}

test "random ZON and Zig tokens end in a value or an error" {
    const tokens = [_][]const u8{
        ".{", "}",  "{",       "(",      ")",    "[",       "]",      "-",         "!",       "?",     "&",      "*",    "**",      "[*]",  "[]",  "~",      "=",     ",",      ".",       ".a",
        "=>", ":",  ";",       "|",      "||",   "|x|",     "try ",   "if(",       "else ",   "for(",  "while(", "fn(",  "switch(", "x",    "1",   "0x1p4",  "\"s\"", "'c'",    "\\\\m\n", "// c\n",
        "+",  "++", "orelse ", "catch ", "and ", "return ", "break ", "comptime ", "struct{", "enum{", "union{", "asm(", "const ",  "var ", "@a(", "error{", "test{", "defer ", "a:{",     "null",
    };
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..10_000) |_| {
        input.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 400)) |_| try input.appendSlice(allocator, tokens[random.uintLessThan(usize, tokens.len)]);
        if (zerde.value.parseSlice(zerde.zon, allocator, input.items)) |parsed| {
            var value = parsed;
            value.deinit(allocator);
        } else |_| {}
    }
}

test "ZON text is UTF-8 and ZON bytes are any bytes" {
    const Text = struct { s: []const u8 = "" };
    // As a raw byte, and written with an escape.
    inline for (.{ ".{ .s = \"\xff\" }", ".{ .s = \"\\xff\" }", ".{ .@\"\\xff\" = 1 }", ".{ .other = \"\xff\" }", ".{ .s = .@\"\\xff\" }" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.zon, Text, allocator, input));
        try std.testing.expectError(error.InvalidUtf8, zerde.value.parseSlice(zerde.zon, allocator, input));
    }
    try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.zon, []const []const u8, allocator, ".{ \"a\", \"\\xff\" }"));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidUtf8, zerde.serialize(zerde.zon, &out.writer, Text{ .s = "\xff" }));

    const Bytes = struct { a: [2]u8, b: zerde.ByteString };
    const bytes: Bytes = .{ .a = .{ 0xff, 0x00 }, .b = .{ .bytes = "\xff\x00" } };
    out.clearRetainingCapacity();
    try zerde.serialize(zerde.zon, &out.writer, bytes);
    const back = try zerde.parseSlice(zerde.zon, Bytes, allocator, out.written());
    defer zerde.free(allocator, back);
    try std.testing.expectEqualDeep(bytes, back);
}

test "a ZON reader that refused its document refuses each later call, and keeps no second tree" {
    var reader = try zerde.zon.sliceDeserializer(std.testing.allocator, ".{ .a = 1, .a = 2 }", .{});
    defer reader.deinit(std.testing.allocator);
    try std.testing.expectError(error.ParseZon, reader.peekKind());
    try std.testing.expectError(error.ParseZon, reader.peekKind());
}

test "a ZON number beyond the range of a double is refused in a dynamic value" {
    try std.testing.expectError(error.FloatOutOfRange, zerde.value.parseSlice(zerde.zon, allocator, "1e999"));
    try std.testing.expectError(error.FloatOutOfRange, zerde.value.parseSlice(zerde.zon, allocator, ".{ -1e400 }"));
    try std.testing.expectEqual(std.math.inf(f64), (try zerde.value.parseSlice(zerde.zon, allocator, "inf")).float);
}

// ---- TOML and YAML documents ------------------------------------------------------------------------------

test "YAML reads its subset as YAML 1.2 does" {
    const cases = [_][2][]const u8{
        .{ "a:\n- 1\n- 2\nb: 3\n", "{\"a\":[1,2],\"b\":3}" },
        .{ "a:\n- 1\n- 2\nadmin_only: true\n", "{\"a\":[1,2],\"admin_only\":true}" },
        .{ "- a:\n  - 1\n  b: 2\n", "[{\"a\":[1],\"b\":2}]" },
        .{ "- a:\n    b: 2\n", "[{\"a\":{\"b\":2}}]" },
        .{ "- a:\n  b: 2\n", "[{\"a\":null,\"b\":2}]" },
        .{ "k:\n- x:\n- y\n", "{\"k\":[{\"x\":null},\"y\"]}" },
        .{ "a: 1 # c\n", "{\"a\":1}" },
        .{ "a: b#c\n", "{\"a\":\"b#c\"}" },
        .{ "a: # c\n  b: 1\n", "{\"a\":{\"b\":1}}" },
        .{ "a: \"x\" # c\n", "{\"a\":\"x\"}" },
        .{ "a: [1] # c\n", "{\"a\":[1]}" },
        .{ "- # c\n- 1 # c\n", "[null,1]" },
        .{ "a # b: c\n", "\"a\"" },
        .{ "- - 1\n  - 2\n- 3\n", "[[1,2],3]" },
        .{ "-\t- 1\n", "[[1]]" },
        .{ "-\n  a: 1\n", "[{\"a\":1}]" },
        .{ "a: {}\n", "{\"a\":{}}" },
        .{ "- {}\n", "[{}]" },
        .{ "a: [{}, [], [1,], [[2], 'x, y', \"]\"]]\n", "{\"a\":[{},[],[1],[[2],\"x, y\",\"]\"]]}" },
        .{ "a: [a:b, c#d]\n", "{\"a\":[\"a:b\",\"c#d\"]}" },
        .{ "a:\n  -\t1\n", "{\"a\":[1]}" },
        .{ "a:\t1\n", "{\"a\":1}" },
        .{ "a : 1\n\"b\" : 2\n", "{\"a\":1,\"b\":2}" },
        .{ "\"a:b\": 'c: d'\n", "{\"a:b\":\"c: d\"}" },
        .{ "a: it's\n", "{\"a\":\"it's\"}" },
        .{ "a: 'it''s'\nb: ''''\nc: ''\n", "{\"a\":\"it's\",\"b\":\"'\",\"c\":\"\"}" },
        .{ "a: x:y\n", "{\"a\":\"x:y\"}" },
        .{ "a:x\n", "\"a:x\"" },
        .{ "...abc\n", "\"...abc\"" },
        .{ "---abc\n", "\"---abc\"" },
        .{ "?a: -b\nc: :d\n", "{\"?a\":\"-b\",\"c\":\":d\"}" },
        .{ "a: Null\nb: NULL\nc: ~\nd:\n", "{\"a\":null,\"b\":null,\"c\":null,\"d\":null}" },
        .{ "a: True\nb: FALSE\nc: tRue\n", "{\"a\":true,\"b\":false,\"c\":\"tRue\"}" },
        .{ "country: no\nenabled: yes\n", "{\"country\":\"no\",\"enabled\":\"yes\"}" },
        .{ "\xef\xbb\xbfb: 3\n", "{\"b\":3}" },
        .{ "a: 1\rb: 2\r\nc: 3", "{\"a\":1,\"b\":2,\"c\":3}" },
        .{ "---\na: 1\n...\n# end\n", "{\"a\":1}" },
        .{ "# start\n--- # document\na: 1\n... # end\n", "{\"a\":1}" },
        .{ "---\t# c\n...\t# c\n", "null" },
        .{ "  ---\n", "\"---\"" },
        .{ "a: \"\\0\\a\\b\\t\\n\\v\\f\\r\\e\\\"\\/\\\\\\ \\\t\"\n", "{\"a\":\"\\u0000\\u0007\\b\\t\\n\\u000b\\f\\r\\u001b\\\"/\\\\ \\t\"}" },
        .{ "a: \"\\N\\_\\L\\P\\x41\\xe9\\u20AC\\U0001F600\"\n", "{\"a\":\"\u{85}\u{a0}\u{2028}\u{2029}A\u{e9}\u{20ac}\u{1f600}\"}" },
    };
    for (cases) |case| try expectDocument(zerde.yaml, case[0], case[1]);
}

test "a YAML bool word is text that a bool field reads" {
    const Doc = struct { country: []const u8, enabled: bool, quiet: ?bool, mode: enum { on, off } };
    const doc = try zerde.parseSlice(zerde.yaml, Doc, allocator, "country: no\nenabled: Yes\nquiet: n\nmode: off\n");
    defer zerde.free(allocator, doc);
    try std.testing.expectEqualStrings("no", doc.country);
    try std.testing.expectEqual(true, doc.enabled);
    try std.testing.expectEqual(@as(?bool, false), doc.quiet);
    try std.testing.expectEqual(.off, doc.mode);
    for ([_][]const u8{ "y", "Y", "yes", "on", "ON" }) |word| {
        var source: [16]u8 = undefined;
        const input = try std.fmt.bufPrint(&source, "a: {s}\n", .{word});
        try std.testing.expectEqual(true, (try zerde.parseSlice(zerde.yaml, struct { a: bool }, allocator, input)).a);
    }
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, struct { a: bool }, allocator, "a: 'yes'\n"));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, struct { a: u8 }, allocator, "a: yes\n"));
}

test "YAML refuses what its subset does not have" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        // Anchors, aliases, tags, block scalars, flow mappings, complex keys, reserved indicators.
        .{ error.UnsupportedYamlFeature, "a: &x 1\n" },
        .{ error.UnsupportedYamlFeature, "b: *x\n" },
        .{ error.UnsupportedYamlFeature, "a: !!str 1\n" },
        .{ error.UnsupportedYamlFeature, "a: |\n  x\n" },
        .{ error.UnsupportedYamlFeature, "a: >-\n  x\n" },
        .{ error.UnsupportedYamlFeature, "a: %x\n" },
        .{ error.UnsupportedYamlFeature, "a: @x\n" },
        .{ error.UnsupportedYamlFeature, "a: `x\n" },
        .{ error.UnsupportedYamlFeature, "a: {b: 1}\n" },
        .{ error.UnsupportedYamlFeature, "a: { }\n" },
        .{ error.UnsupportedYamlFeature, "{\"a\": 1}\n" },
        .{ error.UnsupportedYamlFeature, "&x a: 1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n*x : 2\n" },
        .{ error.UnsupportedYamlFeature, "- &x 1\n" },
        .{ error.UnsupportedYamlFeature, "a: [*x]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b: 1]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b:]\n" },
        .{ error.UnsupportedYamlFeature, "a: [\"b\": 1]\n" },
        .{ error.UnsupportedYamlFeature, "a: [?]\n" },
        .{ error.UnsupportedYamlFeature, "a: [?, b]\n" },
        .{ error.UnsupportedYamlFeature, "a: [b, ?[c]]\n" },
        .{ error.UnsupportedYamlFeature, "a: [:]\n" },
        .{ error.UnsupportedYamlFeature, "a: [{b: 1}]\n" },
        .{ error.UnsupportedYamlFeature, "? a\n: b\n" },
        .{ error.UnsupportedYamlFeature, "?\ta\n" },
        .{ error.UnsupportedYamlFeature, "?\n  a\n" },
        // Directives and more than one document.
        .{ error.UnsupportedYamlFeature, "%YAML 1.2\n---\na: 1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n---\nb: 2\n" },
        .{ error.UnsupportedYamlFeature, "---\n---\n" },
        .{ error.UnsupportedYamlFeature, "--- 1\n" },
        .{ error.UnsupportedYamlFeature, "---\t1\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n---\n" },
        .{ error.UnsupportedYamlFeature, "a: 1\n...\nb: 2\n" },
        .{ error.UnsupportedYamlFeature, "[1]\n%x\n" },
        .{ error.UnsupportedYamlFeature, "... x\n" },
        .{ error.UnsupportedYamlFeature, "...\tx\n" },
        .{ error.UnsupportedYamlFeature, "...\n---\n" },
        // Lines that no node takes, which includes a scalar over two lines.
        .{ error.InvalidYamlIndentation, "a: x\n- 1\nb: 3\n" },
        .{ error.InvalidYamlIndentation, "  b: 1\na: x\n" },
        .{ error.InvalidYamlIndentation, "a: 1\n b: 2\n" },
        .{ error.InvalidYamlIndentation, "a: one\n  two\n" },
        .{ error.InvalidYamlIndentation, "- a\n  b\n" },
        .{ error.InvalidYamlIndentation, "a: 1\nb\n" },
        .{ error.InvalidYamlIndentation, "[1]\n[2]\n" },
        .{ error.InvalidYamlIndentation, "a: 1\n\tb: 2\n" },
        // What follows a value, and what a value may not start with.
        .{ error.UnexpectedToken, "a: \"x\" y\n" },
        .{ error.UnexpectedToken, "a: \"x\"#c\n" },
        .{ error.UnexpectedToken, "a: [1] x\n" },
        .{ error.UnexpectedToken, "a: {} x\n" },
        .{ error.UnexpectedToken, "\"a\":1\n" },
        .{ error.UnexpectedToken, "[a]: 1\n" },
        .{ error.UnexpectedToken, "a: b: c\n" },
        .{ error.UnexpectedToken, "a: b:\n" },
        .{ error.UnexpectedToken, "a: : b\n" },
        .{ error.UnexpectedToken, "a: }\n" },
        .{ error.UnexpectedToken, "a: ]\n" },
        .{ error.UnexpectedToken, "a: ,x\n" },
        .{ error.UnexpectedToken, "}\n" },
        .{ error.UnexpectedToken, "a: - 1\n" },
        .{ error.UnexpectedToken, "a: -\t1\n" },
        .{ error.UnexpectedToken, "a: -\n" },
        .{ error.UnexpectedToken, "a: [- 1]\n" },
        .{ error.UnexpectedToken, "a: [-]\n" },
        .{ error.UnexpectedToken, "a: [-, b]\n" },
        .{ error.UnexpectedToken, "a: [[b, -]]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1,,2]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [,]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1\n" },
        .{ error.InvalidYamlFlowSequence, "a: [1, # c\n" },
        .{ error.InvalidYamlFlowSequence, "a: [\"x\" y]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [x #c]\n" },
        .{ error.InvalidYamlFlowSequence, "a: [b[c]]\n" },
        .{ error.ExpectedMappingKey, ": 1\n" },
        .{ error.ExpectedMappingKey, "a: 1\n: 2\n" },
        .{ error.InvalidYamlString, "a: \"x\n" },
        .{ error.InvalidYamlString, "a: 'x''\n" },
        .{ error.InvalidYamlEscape, "a: \"\\q\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\x4\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\ud800\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\U00110000\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\U00200041\"\n" },
        .{ error.InvalidYamlEscape, "a: \"\\UFFFFFFFF\"\n" },
        .{ error.InvalidYamlEscape, "a: \"x\\\n" },
        .{ error.DuplicateField, "a: 1\n\"a\": 2\n" },
        .{ error.DuplicateField, "\"a\\n\": 1\n\"a\\n\": 2\n" },
        .{ error.InvalidYamlCharacter, "a: \x00\n" },
        .{ error.InvalidYamlCharacter, "a: \x7f\n" },
        // Far enough into the input for the vector scan, and at every offset of it.
        .{ error.InvalidYamlCharacter, "a: " ++ @as([200]u8, @splat('x')) ++ "\x7f" ++ @as([200]u8, @splat('x')) ++ "\n" },
        .{ error.InvalidYamlCharacter, "a: " ++ @as([300]u8, @splat('x')) ++ "\x00" },
        .{ error.InvalidYamlCharacter, "# \x0c\n" },
        .{ error.InvalidUtf8, "a: \xff\n" },
        .{ error.InvalidUtf8, "# \xc0\xaf\n" },
    };
    for (cases) |case| try expectDocumentError(zerde.yaml, case[0], case[1]);
}

test "TOML refuses control characters, a lone CR and tables defined twice" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.InvalidStringCharacter, "a = \"\x00\"\n" },
        .{ error.InvalidStringCharacter, "a = \"\x7f\"\n" },
        .{ error.InvalidStringCharacter, "a = \"\\n\x1f\"\n" },
        .{ error.InvalidStringCharacter, "a = \"x\ny\"\n" },
        .{ error.InvalidStringCharacter, "# \x00\na = 1\n" },
        .{ error.InvalidStringCharacter, "a = 1 # \x7f\n" },
        .{ error.InvalidStringCharacter, "a = [ # \x0b\n]\n" },
        .{ error.UnexpectedToken, "a = 1\rb = 2\n" },
        .{ error.UnexpectedToken, "# c\ra = 1\n" },
        .{ error.UnexpectedToken, "a = [1,\r2]\n" },
        .{ error.InvalidUtf8, "a = \"\xff\"\n" },
        .{ error.DuplicateField, "a.b = 1\n[a]\n" },
        .{ error.DuplicateField, "[a.b]\n[a]\nb.c = 1\n" },
        .{ error.DuplicateField, "[a.b.c]\nz = 9\n[a]\nb.c.t = 1\n" },
        .{ error.DuplicateField, "[a]\n[a]\n" },
        .{ error.DuplicateField, "[a.b]\n[a]\n[a]\n" },
        .{ error.DuplicateField, "[[a]]\n[x]\n[[x.y]]\n[x]\n" },
        .{ error.DuplicateField, "[x]\n[[x.y]]\n[z]\n[x.y.q]\n[x]\n" },
        .{ error.DuplicateField, "[[x.y]]\n[x]\ny.q = 1\n" },
        .{ error.DuplicateField, "\"a\\n\" = 1\n\"a\\n\" = 2\n" },
        .{ error.DuplicateField, "a = 1\na = 2\n" },
        .{ error.UnexpectedType, "a = 1\n[a]\n" },
        .{ error.UnexpectedType, "[[a]]\n[a]\n" },
        .{ error.UnexpectedType, "a = 1\na.b = 2\n" },
        .{ error.UnexpectedEndOfInput, "a = [[\"b\"]" },
        .{ error.UnexpectedEndOfInput, "a = [[1]" },
        .{ error.UnexpectedEndOfInput, "a = [\"\\n\"" },
        .{ error.UnexpectedToken, "a = [[\"x\"] x" },
    };
    for (cases) |case| try expectDocumentError(zerde.toml, case[0], case[1]);
}

test "TOML reads tables as TOML defines them" {
    const cases = [_][2][]const u8{
        // A header may name the parent of a table that has one already, once.
        .{ "[a.b]\nx = 1\n[a]\ny = 2\n", "{\"a\":{\"b\":{\"x\":1},\"y\":2}}" },
        // Dotted keys extend their own tables, and a header may add a table below one.
        .{ "a.b = 1\na.c = 2\n[a.d]\ne = 3\n", "{\"a\":{\"b\":1,\"c\":2,\"d\":{\"e\":3}}}" },
        .{ "[[t]]\na.b = 1\n[[t]]\na.b = 2\n[t.u]\n", "{\"t\":[{\"a\":{\"b\":1}},{\"a\":{\"b\":2},\"u\":{}}]}" },
        .{ "a = \"\t\" # \t\r\nb = [\r\n 1, # c\r\n]\r\n", "{\"a\":\"\\t\",\"b\":[1]}" },
    };
    for (cases) |case| try expectDocument(zerde.toml, case[0], case[1]);
}

fn expectNestingBound(comptime Format: type, comptime too_deep: anyerror, open: []const u8, close: []const u8, head: []const u8) !void {
    const Sample = struct {
        fn text(levels: usize, o: []const u8, c: []const u8, h: []const u8) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, h);
            for (0..levels) |_| try out.appendSlice(allocator, o);
            for (0..levels) |_| try out.appendSlice(allocator, c);
            try out.append(allocator, '\n');
            return out.toOwnedSlice(allocator);
        }
    };
    // 128 containers with the root table or mapping.
    const fits = try Sample.text(127, open, close, head);
    defer allocator.free(fits);
    var value = try zerde.value.parseSlice(Format, allocator, fits);
    value.deinit(allocator);
    for ([_]usize{ 128, 200_000 }) |levels| {
        const deep = try Sample.text(levels, open, close, head);
        defer allocator.free(deep);
        try expectDocumentError(Format, too_deep, deep);
    }
}

test "TOML and YAML refuse more than 128 open containers" {
    // TOML counts its arrays in the parser; the root table is one more container of the read.
    try expectDocumentError(zerde.toml, error.TomlNestingTooDeep, "a = " ++ @as([129]u8, @splat('[')) ++ @as([129]u8, @splat(']')));
    try expectNestingBound(zerde.toml, error.TomlNestingTooDeep, "[", "]", "a = ");
    try expectNestingBound(zerde.yaml, error.YamlNestingTooDeep, "[", "]", "a: ");
    try expectNestingBound(zerde.yaml, error.YamlNestingTooDeep, "- ", "", "a:\n");
    // A parse that stops in the document, not in the read: every level a block of its own.
    var blocks: std.ArrayList(u8) = .empty;
    defer blocks.deinit(allocator);
    for (0..129) |level| {
        for (0..level) |_| try blocks.append(allocator, ' ');
        try blocks.appendSlice(allocator, "a:\n");
    }
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.YamlNestingTooDeep, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, blocks.items, &diagnostic, .{}, .{}));
    try std.testing.expect(diagnostic.location.offset != null);
}

test "a table of TOML keys finds every repeated key across its index runs" {
    // Each size up to 70 spans another set of sorted runs; the keys go in out of order.
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    for (0..70) |n| {
        const key = (n * 37) % 70;
        try input.writer.print("k{d} = 1\n", .{key});
        const end = input.written().len;
        for (0..n + 1) |earlier| {
            try input.writer.print("k{d} = 1\n", .{(earlier * 37) % 70});
            try std.testing.expectError(error.DuplicateField, zerde.parseSlice(zerde.toml, struct {}, allocator, input.written()));
            input.shrinkRetainingCapacity(end);
        }
        _ = try zerde.parseSlice(zerde.toml, struct {}, allocator, input.written());
    }
}

fn DocumentEverywhere(comptime Format: type) type {
    return struct {
        fn parse(gpa: std.mem.Allocator, input: []const u8) !void {
            var value = try zerde.value.parseSlice(Format, gpa, input);
            value.deinit(gpa);
            var reader = std.Io.Reader.fixed(input);
            var from_reader = try zerde.value.deserialize(Format, gpa, &reader);
            from_reader.deinit(gpa);
        }
    };
}

test "TOML and YAML documents are freed after a failed allocation" {
    const toml = "\"a\\n\" = \"b\\t\"\nc.d = [[\"e\\n\"], [1]]\nl = { m.n = [{ \"o\\n\" = \"\"\"p\\\n\"\"\" }], q = 1 }\n[f.g]\nh = 1\n[[i]]\nj = \"\\u00e9\"\n[[i]]\nk0 = 0\nk1 = 1\nk2 = 2\nk3 = 3\nk4 = 4\nk5 = 5\nk6 = 6\nk7 = 7\nk8 = 8\nk9 = 9\nka = 1\nkb = 2\nkc = 3\nkd = 4\nke = 5\nkf = 6\nkg = 7\n";
    const yaml = "\"a\\n\": \"b\\t\"\nc:\n  d: [[\"e\\n\"], [1]]\n  f:\n  - g: 'h''i'\n    j: {}\n  - - 1\nk0: 0\nk1: 1\nk2: 2\nk3: 3\nk4: 4\nk5: 5\nk6: 6\nk7: 7\nk8: 8\nk9: 9\nka: 1\nkb: 2\nkc: 3\nkd: 4\nke: 5\n";
    try std.testing.checkAllAllocationFailures(moving_allocator, DocumentEverywhere(zerde.toml).parse, .{@as([]const u8, toml)});
    try std.testing.checkAllAllocationFailures(moving_allocator, DocumentEverywhere(zerde.yaml).parse, .{@as([]const u8, yaml)});
}

test "YAML writes nested mappings and sequences in columns it reads back" {
    const Inner = struct { x: u8, z: ?u8 = null };
    const Empty = struct {};
    const Item = struct { inner: Inner, y: u8 };
    const Doc = struct {
        items: []const Item,
        optional: []const struct { inner: ?Inner, after: ?Inner },
        nested: []const []const Item,
        empty: Empty,
        empties: []const Empty,
        holder: []const struct { e: Empty, f: ?Empty, l: []const u8 },
        deep: struct { a: struct { b: []const []const []const u8 } },
        lists: []const []const []const Inner,
        bytes: []const zerde.ByteString,
        one: zerde.ByteString,
    };
    const item: Item = .{ .inner = .{ .x = 1 }, .y = 2 };
    const value: Doc = .{
        .items = &.{ item, .{ .inner = .{ .x = 3, .z = 4 }, .y = 5 } },
        .optional = &.{ .{ .inner = .{ .x = 1 }, .after = null }, .{ .inner = null, .after = .{ .x = 2 } } },
        .nested = &.{ &.{ item, item }, &.{}, &.{item} },
        .empty = .{},
        .empties = &.{ .{}, .{} },
        .holder = &.{.{ .e = .{}, .f = .{}, .l = "v" }},
        .deep = .{ .a = .{ .b = &.{ &.{ "a", "b" }, &.{} } } },
        .lists = &.{&.{&.{.{ .x = 7 }}}},
        .bytes = &.{ .{ .bytes = "ab" }, .{ .bytes = "" } },
        .one = .{ .bytes = "c d" },
    };
    inline for (.{ 0, 1, 2, 4, 40 }) |width| {
        try expectWritesBack(zerde.yaml, Doc, value, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const Item, value.items, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const ?Item, &.{ item, null }, .{ .indent_width = width });
        try expectWritesBack(zerde.yaml, []const []const u8, &.{ "a", "", "- b" }, .{ .indent_width = width });
    }
    try expectWritesBack(zerde.yaml, Empty, .{}, .{});

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Columns = struct { l: []const Item, e: Empty, y: []const u8 };
    try zerde.serializeWith(zerde.yaml, &out.writer, Columns{ .l = &.{item}, .e = .{}, .y = "no" }, .{}, .{ .indent_width = 4 });
    try std.testing.expectEqualStrings(
        \\l:
        \\    -   inner:
        \\            x: 1
        \\            z: null
        \\        "y": 2
        \\e: {}
        \\"y": "no"
    , out.written());
}

test "TOML writes an optional list of structs and bytes as it reads them" {
    const Row = struct { x: u8 };
    const Doc = struct {
        t: ?[]const Row,
        u: ?*const []const Row,
        nested: struct { t: ?[2]Row },
        bytes: []const zerde.ByteString,
        one: zerde.ByteString,
        maybe: ?zerde.ByteString,
    };
    const rows: []const Row = &.{.{ .x = 1 }};
    try expectWritesBack(zerde.toml, Doc, .{
        .t = rows,
        .u = &rows,
        .nested = .{ .t = .{ .{ .x = 2 }, .{ .x = 3 } } },
        .bytes = &.{ .{ .bytes = "ab" }, .{ .bytes = "\x7f" } },
        .one = .{ .bytes = "c" },
        .maybe = .{ .bytes = "d" },
    }, .{});
}

test "a YAML string that reads as something else is written quoted" {
    for ([_][]const u8{ "\u{FEFF}abc", "...", "... abc", "...abc", "--- abc", " lead", " 1", " true", "''", "\"x\"", "!x", "&x", "*x", "|", ">", "%x", "@x", "`x", "=", "<<", "yes", "N", "off", "Null", "a\u{85}b", "a\u{9f}", "\u{2028}", "\u{2029}", "\x00\x01\x08\x7f" }) |text| {
        const Doc = struct { v: []const u8 };
        try expectWritesBack(zerde.yaml, Doc, .{ .v = text }, .{});
        try expectWritesBack(zerde.yaml, []const u8, text, .{});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, text);
        // `...abc` is plain text to every parser; the others only mean themselves quoted.
        if (!std.mem.eql(u8, text, "...abc")) try std.testing.expectEqual('"', out.written()[0]);
    }
}

test "a YAML string or key that another parser may take for a number or a date is written quoted" {
    for ([_][]const u8{
        "1_",   "-1_",  "+1_0_", "1_.5", "1._",   ".5_",        "1__0",     "1e1_", "1e_+5", "._e1", "1_E5", "0x_", "0X1_", "0_x1F", "0xc_",
        "0B1_", "0b+1", "0o-7",  "0O7_", "+_0x1", "2001-01-01", "2001-1-1",
    }) |text| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, text);
        try std.testing.expectEqual('"', out.written()[0]);
        try expectWritesBack(zerde.yaml, []const u8, text, .{});
    }
    // No parser takes these for a number: they hold two points or another character.
    for ([_][]const u8{ "1.2.3", "10.0.0.1", "v1_2", "_1", "1_g", "2001-01-01x86z", "12 34" }) |text| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(zerde.yaml, &out.writer, text);
        try std.testing.expectEqualStrings(text, out.written());
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try zerde.serialize(zerde.yaml, &out.writer, struct { @"1_": u8 = 1, @"2001-01-01": u8 = 2, @"0b+1": u8 = 3, @"0o-7": u8 = 4, v1_2: u8 = 5 }{});
    try std.testing.expectEqualStrings("\"1_\": 1\n\"2001-01-01\": 2\n\"0b+1\": 3\n\"0o-7\": 4\nv1_2: 5", out.written());
}

test "TOML and YAML refuse text that is not UTF-8, read and written" {
    const bad = "a\xffb";
    const Doc = struct { a: []const u8 };
    for ([_][]const u8{ "a = \"" ++ bad ++ "\"", "a = [\"" ++ bad ++ "\"]", "\"" ++ bad ++ "\" = 1", "a = \"x\"\nskipped = \"" ++ bad ++ "\"", "a = \"x\"\n\"" ++ bad ++ "\" = 1" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.toml, Doc, allocator, input));
    }
    for ([_][]const u8{ "a: " ++ bad, "a: [" ++ bad ++ "]", bad ++ ": 1", "a: x\nskipped: \"" ++ bad ++ "\"", "a: x\n" ++ bad ++ ": 1" }) |input| {
        try std.testing.expectError(error.InvalidUtf8, zerde.parseSlice(zerde.yaml, Doc, allocator, input));
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ zerde.toml, zerde.yaml }) |Format| {
        // A field, lists of strings, quoted and plain, and a key.
        for ([_][]const u8{ bad, "- " ++ bad }) |text| {
            try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, Doc{ .a = text }));
            try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { l: []const []const u8 }{ .l = &.{ "ok", text } }));
            try std.testing.expectError(error.InvalidUtf8, Format.writeKey(&out.writer, text));
        }
        // A TOML or YAML document holds text only, so a byte array and a byte string are checked as text.
        try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { b: [2]u8 }{ .b = .{ 0xff, 0 } }));
        try std.testing.expectError(error.InvalidUtf8, zerde.serialize(Format, &out.writer, struct { b: zerde.ByteString }{ .b = .{ .bytes = "\xff\x00" } }));
    }
    try std.testing.expectError(error.InvalidUtf8, zerde.serialize(zerde.yaml, &out.writer, @as([]const u8, bad)));
}

/// A recursive value of `n` nested lists, each a mapping and a sequence, and at the bottom a list of numbers.
const Chain = struct { v: u8 = 1, l: ?[]const Chain = null, e: ?[]const u16 = null, deeper: ?[]const []const u16 = null, grid: ?[]const []const Chain = null };

fn chain(arena: std.mem.Allocator, lists: usize, bottom: Chain) !Chain {
    var value = bottom;
    for (0..lists) |_| value = .{ .l = try arena.dupe(Chain, &.{value}) };
    return value;
}

test "the TOML and YAML writers take as many open containers as their readers" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The root, 63 lists of one mapping each and one list of numbers are 128 containers; a list in a list is 129.
    const fits = try chain(arena, 63, .{ .e = &.{1} });
    const too_deep = [_]Chain{
        try chain(arena, 63, .{ .deeper = &.{&.{1}} }),
        try chain(arena, 63, .{ .grid = &.{&.{}} }),
        try chain(arena, 64, .{}),
        try chain(arena, 200, .{}),
    };
    inline for (.{ zerde.toml, zerde.yaml }, .{ error.TomlNestingTooDeep, error.YamlNestingTooDeep }) |Format, err| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, fits, .{ .omit_null_fields = true }, .{});
        _ = try zerde.parseSlice(Format, Chain, arena, out.written());
        for (too_deep) |value| {
            out.clearRetainingCapacity();
            try std.testing.expectError(err, zerde.serializeWith(Format, &out.writer, value, .{ .omit_null_fields = true }, .{}));
        }
    }
}

test "the TOML and YAML writers refuse an integer beyond 128 bits" {
    const Wide = struct { x: u128, l: []const u256 };
    const top: u128 = std.math.maxInt(i128);
    try expectWritesBack(zerde.toml, Wide, .{ .x = top, .l = &.{top} }, .{});
    try expectWritesBack(zerde.yaml, Wide, .{ .x = top, .l = &.{top} }, .{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    inline for (.{ zerde.toml, zerde.yaml }) |Format| {
        const E = enum(u128) { a, _ };
        const P = packed struct(u128) { x: u128 };
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { x: u128 }{ .x = top + 1 }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, Wide{ .x = 0, .l = &.{top + 1} }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { e: []const E }{ .e = &.{@fromBackingInt(@intCast(top + 1))} }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { e: E }{ .e = @fromBackingInt(@intCast(top + 1)) }));
        try std.testing.expectError(error.IntegerOverflow, zerde.serialize(Format, &out.writer, struct { p: []const P }{ .p = &.{.{ .x = top + 1 }} }));
    }
}

test "a YAML integer beyond 128 bits is refused, not read as text" {
    const nines: [41]u8 = @splat('9');
    for ([_][]const u8{ &nines, "-" ++ &@as([41]u8, @splat('9')), "0x1" ++ &@as([32]u8, @splat('f')) }) |number| {
        const input = try std.fmt.allocPrint(allocator, "x: {s}\n", .{number});
        defer allocator.free(input);
        try expectDocumentError(zerde.yaml, error.InvalidNumber, input);
        // As a string it is written quoted, and so is a key.
        try expectWritesBack(zerde.yaml, struct { x: []const u8 }, .{ .x = number }, .{});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.yaml.writeKey(&out.writer, number);
        try std.testing.expectEqual('"', out.written()[0]);
    }
    // Digits and then a letter are text, however many.
    try expectDocument(zerde.yaml, "a: " ++ &@as([41]u8, @splat('9')) ++ "x\n", "{\"a\":\"" ++ &@as([41]u8, @splat('9')) ++ "x\"}");
}

test "a TOML or YAML number reads into a float wider than a double without rounding" {
    inline for (.{ f80, f128, c_longdouble }) |Wide| {
        const Doc = struct { x: Wide, l: []const Wide };
        const tiny: Wide = 0.1;
        try expectWritesBack(zerde.toml, Doc, .{ .x = tiny, .l = &.{ tiny, -1.5 } }, .{});
        try expectWritesBack(zerde.yaml, Doc, .{ .x = tiny, .l = &.{ tiny, -1.5 } }, .{});
    }
    // An integer is rounded once: by way of an `f128` this one would round down to 2^126.
    const big: i128 = (1 << 126) + (1 << 73) + 1;
    var source: [64]u8 = undefined;
    const rounded = try zerde.parseSlice(zerde.yaml, struct { x: f64 }, allocator, try std.fmt.bufPrint(&source, "x: {d}\n", .{big}));
    try std.testing.expectEqual(@as(u64, 0x47d0000000000001), @as(u64, @bitCast(rounded.x)));
    try std.testing.expectEqual(rounded.x, (try zerde.parseSlice(zerde.toml, struct { x: f64 }, allocator, try std.fmt.bufPrint(&source, "x = {d}\n", .{big}))).x);
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, struct { x: f16 }, allocator, "x = 100000\n"));
    const Doc = struct { x: f128 };
    try std.testing.expectEqual(@as(f128, 9007199254740993), (try zerde.parseSlice(zerde.yaml, Doc, allocator, "x: 9007199254740993\n")).x);
    try std.testing.expectEqual(@as(f128, 1e999), (try zerde.parseSlice(zerde.yaml, Doc, allocator, "x: 1e999\n")).x);
    try std.testing.expectEqual(@as(f128, 1e999), (try zerde.parseSlice(zerde.toml, Doc, allocator, "x = 1e999\n")).x);
    try std.testing.expectEqual(std.math.inf(f128), (try zerde.parseSlice(zerde.toml, Doc, allocator, "x = inf\n")).x);
    try std.testing.expectError(error.FloatOutOfRange, zerde.parseSlice(zerde.toml, Doc, allocator, "x = 1e99999\n"));
}

test "a repeated YAML key is reported at its own line" {
    for ([_]struct { []const u8, usize }{
        .{ "a: 1\na: 2\nb: 3\nc: 4\n", 5 },
        .{ "a: 1\na: 2\n", 5 },
        .{ "a: 1\na:\n  x: 1\nb: 2\n", 5 },
        .{ "- a: 1\n  a: 2\n", 9 },
    }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.DuplicateField, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, case[0], &diagnostic, .{}, .{}));
        try std.testing.expectEqual(@as(?usize, case[1]), diagnostic.location.offset);
    }
}

test "TOML ignores space inside a header's brackets" {
    try expectDocument(zerde.toml, "[ a . b ]\nx = 1\n[[ c ]]\n", "{\"a\":{\"b\":{\"x\":1}},\"c\":[{}]}");
}
