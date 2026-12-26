//! What YAML 1.2 says of the forms that YAML encoders write: scalars over more than one line, block scalars, flow collections,
//! explicit keys and `!!binary`.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;
const support = @import("support.zig");

const expectDocument = support.expectDocument;
const expectDocumentError = support.expectDocumentError;

fn expectAll(cases: []const [2][]const u8) !void {
    for (cases) |case| try expectDocument(zerde.yaml, case[0], case[1]);
}

fn expectRefusedAll(expected: anyerror, inputs: []const []const u8) !void {
    for (inputs) |input| try expectDocumentError(zerde.yaml, expected, input);
}

// ---- plain and quoted scalars over more than one line -------------------------------------------------------------

test "a YAML plain scalar goes on over lines that are indented more than its parent" {
    try expectAll(&.{
        .{ "a: one\n  two\n\n  three\n\n\n  four\nb: 1\n", "{\"a\":\"one two\\nthree\\n\\nfour\",\"b\":1}" },
        .{ "a:\n  one\n  two\n", "{\"a\":\"one two\"}" },
        .{ "a:\n    one\n  two\n", "{\"a\":\"one two\"}" },
        .{ "- one\n two\n- three\n", "[\"one two\",\"three\"]" },
        .{ "- a: one\n    two\n  b: 2\n", "[{\"a\":\"one two\",\"b\":2}]" },
        .{ "- - one\n   two\n", "[[\"one two\"]]" },
        .{ "one\ntwo\n\nthree\n", "\"one two\\nthree\"" },
        // What would start something else on a first line is text on a later one.
        .{ "a: b\n  - c\n  [d] {e}\n  *f &g !h |i >j %k @l `m \"n\n  ? o :p c#d\n", "{\"a\":\"b - c [d] {e} *f &g !h |i >j %k @l `m \\\"n ? o :p c#d\"}" },
        .{ "a: one  \n\t\n   \t two \t\nb: 1", "{\"a\":\"one\\ntwo\",\"b\":1}" },
        .{ "one\r\ntwo\r\n\r\nthree\rfour", "\"one two\\nthree four\"" },
        // A comment ends it, and so does a marker.
        .{ "a: one # c\nb: two\n", "{\"a\":\"one\",\"b\":\"two\"}" },
        .{ "a: one\n  two # c\nb: 1\n", "{\"a\":\"one two\",\"b\":1}" },
        .{ "a: one\n  # c\nb: 1\n", "{\"a\":\"one\",\"b\":1}" },
        .{ "one\n...\n", "\"one\"" },
        // The folded text is classified as a whole, so it is text though each line is a number.
        .{ "a: 1\n  000\n", "{\"a\":\"1 000\"}" },
        .{ "a:\n  12\n", "{\"a\":12}" },
    });
    try expectRefusedAll(error.UnexpectedToken, &.{ "a: one\n  b: two\n", "a: one\n  two:\n", "one\ntwo: 3\n" });
    try expectRefusedAll(error.InvalidYamlIndentation, &.{
        "a: one # c\n  two\n",
        "a: one\n  # c\n  two\n",
        "a: 1\nb\n",
        "  a: one\n  two\n",
        "a: one\n\ttwo\n",
    });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{"one\n---\n"});
    try expectRefusedAll(error.InvalidYamlCharacter, &.{"a: one\n  two\x00\n"});
}

test "a YAML quoted scalar goes on over more than one line" {
    try expectAll(&.{
        .{ "a: \"one  \n   two\n\n  three\"\n", "{\"a\":\"one two\\nthree\"}" },
        .{ "a: 'one  \n   two\n\n\n  three'\n", "{\"a\":\"one two\\n\\nthree\"}" },
        .{ "a: ' one\n\n  '\nb: \"\n  two\n  \"\n", "{\"a\":\" one\\n\",\"b\":\" two \"}" },
        .{ "a: 'it''s\n  ''quoted'''\n", "{\"a\":\"it's 'quoted'\"}" },
        .{ "a: \"one \\\n  two\"\n", "{\"a\":\"one two\"}" },
        .{ "a: \"one\\\n\n  two\"\n", "{\"a\":\"one\\ntwo\"}" },
        .{ "a: \"one\\ \n  two\\t\n  three\"\n", "{\"a\":\"one  two\\t three\"}" },
        .{ "a: \"one\\\t \n  two \\\\\n  three\"\n", "{\"a\":\"one\\t two \\\\ three\"}" },
        .{ "a: \"one\n  \\ two\n  # three\"\nb: 1\n", "{\"a\":\"one  two # three\",\"b\":1}" },
        .{ "- 'one\n two'\n- \"three\n four\" # c\n", "[\"one two\",\"three four\"]" },
        .{ "'one\ntwo'\n", "\"one two\"" },
    });
    // The closing quote, and each line before it, is indented more than the parent.
    try expectRefusedAll(error.InvalidYamlString, &.{
        "a: \"one\ntwo\"\n",
        "a: \"one\n two\n\"\n",
        "- 'one\ntwo'\n",
        "a: \"one\n",
        "'one\n---\ntwo'\n",
        "\"one\n... two\"\n",
    });
    // A key stays on its line.
    try expectRefusedAll(error.UnexpectedToken, &.{ "\"a\n  b\": 1\n", "k:\n  'a\n  b': 1\n" });
    try expectRefusedAll(error.InvalidYamlString, &.{"a: 1\n\"b\n c\": 2\n"});
    try expectRefusedAll(error.UnexpectedToken, &.{"a: \"one\n  two\" three\n"});
}

test "a YAML string over more than one line is copied into the caller's memory" {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const input = "a: one\n  two\nb: \"three\n  four\"\n";
    const doc = try zerde.parseSliceAliased(zerde.yaml, struct { a: []const u8, b: []const u8 }, arena.allocator(), input);
    try std.testing.expectEqualStrings("one two", doc.a);
    try std.testing.expectEqualStrings("three four", doc.b);
}

// ---- block scalars ------------------------------------------------------------------------------------------------

test "a YAML literal block scalar keeps its lines" {
    try expectAll(&.{
        .{ "a: |\n  one\n   two  \n\n  # three\n\nb: 1\n", "{\"a\":\"one\\n two  \\n\\n# three\\n\",\"b\":1}" },
        .{ "a: |-\n  one\n  two\n\n", "{\"a\":\"one\\ntwo\"}" },
        .{ "a: |+\n  one\n\n\nb: 1\n", "{\"a\":\"one\\n\\n\\n\",\"b\":1}" },
        .{ "a: |\n\n\n  one\n", "{\"a\":\"\\n\\none\\n\"}" },
        .{ "a: |\n  one", "{\"a\":\"one\"}" },
        .{ "a: |+\n  one", "{\"a\":\"one\"}" },
        .{ "a: |+\n  one\n  ", "{\"a\":\"one\\n\"}" },
        .{ "a: |\r\n  one\r\n  two\r\n", "{\"a\":\"one\\ntwo\\n\"}" },
        .{ "a: |\n  \tone\n", "{\"a\":\"\\tone\\n\"}" },
        // Without content.
        .{ "a: |\nb: |-\nc: |+\n\n\nd: >\n    \n", "{\"a\":\"\",\"b\":\"\",\"c\":\"\\n\\n\",\"d\":\"\"}" },
        .{ "a: |+ # c\n", "{\"a\":\"\"}" },
        // The indentation indicator counts from the parent's column, and either indicator may come first.
        .{ "a: |2\n    one\n  two\n", "{\"a\":\"  one\\ntwo\\n\"}" },
        .{ "- a: |-1\n    one\n- |1-\n  two\n", "[{\"a\":\" one\"},\" two\"]" },
        .{ "a:\n- |2\n   one\n", "{\"a\":[\" one\\n\"]}" },
        .{ "a: |2\n      \n  one\n", "{\"a\":\"    \\none\\n\"}" },
        // Wherever a value stands.
        .{ "|\none\ntwo\n", "\"one\\ntwo\\n\"" },
        .{ "- |-\n  one\n- - >-\n     two\n", "[\"one\",[\"two\"]]" },
        .{ "a:\n  |-\n  one\n", "{\"a\":\"one\"}" },
        .{ "a: |-\n  123\n", "{\"a\":\"123\"}" },
        .{ "|-\n  one\n...\n", "\"one\"" },
        .{ "|\none\n...\n", "\"one\\n\"" },
    });
    try expectRefusedAll(error.InvalidYamlIndentation, &.{
        "a: |\n     \n  one\n",
        "a: |\n    one\n  two\n",
        "a: |\n one\n\t\n two\n",
    });
    try expectRefusedAll(error.InvalidYamlIndentation, &.{ "a: |\n\t\nb: 1\n", "a: |\n  x\n \t\nb: 1\n" });
    try expectRefusedAll(error.UnexpectedToken, &.{ "a: |0\n  one\n", "a: |10\n  one\n", "a: |--\n  one\n", "a: |x\n  one\n", "a: |#c\n  one\n", "a: | one\n" });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{ "a: [|]\n", "a: [>b]\n", "a: |\n  one\n---\n" });
    try expectRefusedAll(error.InvalidYamlCharacter, &.{"a: |\n  one\x00\n"});
}

test "a YAML folded block scalar joins its lines, but those that are indented more" {
    try expectAll(&.{
        .{ "a: >\n  one\n  two\n\n  three\n\n\n  four\n", "{\"a\":\"one two\\nthree\\n\\nfour\\n\"}" },
        .{ "a: >-\n  one\n   two\n   three\n  four\n  five\n", "{\"a\":\"one\\n two\\n three\\nfour five\"}" },
        .{ "a: >-\n  one\n\n   two\n\n  three\n", "{\"a\":\"one\\n\\n two\\n\\nthree\"}" },
        .{ "a: >\n\n  one\n  \ttwo\n", "{\"a\":\"\\none\\n\\ttwo\\n\"}" },
        .{ "a: >+\n  one\n\n", "{\"a\":\"one\\n\\n\"}" },
    });
}

// ---- flow collections ---------------------------------------------------------------------------------------------

test "a YAML flow mapping is read" {
    try expectAll(&.{
        .{ "a: {b: 1, c: [2, {d: e}], f: {}, g: { }}\n", "{\"a\":{\"b\":1,\"c\":[2,{\"d\":\"e\"}],\"f\":{},\"g\":{}}}" },
        .{ "{\"a\":1, 'b' :[true], \"c\":{\"d\":null}}\n", "{\"a\":1,\"b\":[true],\"c\":{\"d\":null}}" },
        // A key without a value is null, a comma may end the list, and `? ` changes nothing.
        .{ "{a, b: , \"c\", ? d, ? e: 1,}\n", "{\"a\":null,\"b\":null,\"c\":null,\"d\":null,\"e\":1}" },
        .{ "{a:b: c, d e: f g, 1: 2}\n", "{\"a:b\":\"c\",\"d e\":\"f g\",\"1\":2}" },
        .{ "- {a: 1}\n- {b: \"}\"} # c\n", "[{\"a\":1},{\"b\":\"}\"}]" },
    });
    try expectRefusedAll(error.InvalidYamlFlowMapping, &.{ "a: {,}\n", "a: {b,,c}\n", "a: {b: 1\n", "a: {b: 1]\n", "a: {\"b\" c}\n", "a: {#b}\n", "a: {? \n" });
    try expectRefusedAll(error.ExpectedMappingKey, &.{ "a: {: 1}\n", "a: {? : 1}\n", "a: {? }\n", "a: {?\n , b}\n" });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{ "a: {[b]: 1}\n", "a: {{}: 1}\n", "a: {? [b]: 1}\n", "a: {!!str b: 1}\n", "a: {&x b: 1}\n", "a: {b: *x}\n", "a: {!!binary aGk=: 1}\n" });
    try expectRefusedAll(error.DuplicateField, &.{"a: {b: 1, \"b\": 2}\n"});
    try expectRefusedAll(error.UnexpectedToken, &.{"a: {b: 1} c\n"});
}

test "a YAML flow collection goes over lines that are indented more than its parent" {
    try expectAll(&.{
        .{ "a: [1,\n  2, 3\n  ]\nb: {c: d,\n\n    e: [\n      ]\n }\n", "{\"a\":[1,2,3],\"b\":{\"c\":\"d\",\"e\":[]}}" },
        .{ "[\n# c\n1, # c\n  # c\n2\n# c\n]\n", "[1,2]" },
        .{ "a: [b,\n# c\n  d]\n", "{\"a\":[\"b\",\"d\"]}" },
        .{ "- [one\n  two, \"three\n  four\", 'five\n\n  six']\n", "[[\"one two\",\"three four\",\"five\\nsix\"]]" },
        .{ "{one\n  two\n  : three\n  four}\n", "{\"one two\":\"three four\"}" },
        .{ "{\"a\"\n:\n1\n}\n", "{\"a\":1}" },
        .{ "a:\n  [\n  b\n  ]\n", "{\"a\":[\"b\"]}" },
        .{ "a: [b\n \t, c]\n", "{\"a\":[\"b\",\"c\"]}" },
    });
    try expectRefusedAll(error.InvalidYamlFlowSequence, &.{
        "a: [b,\nc]\n",
        "a: [b\n]\n",
        "- [b,\nc]\n",
        "[b,\n---\nc]\n",
        "a: [b # c\n  d]\n",
        "a: [b\n  # c\n  d]\n",
    });
    try expectRefusedAll(error.InvalidYamlFlowMapping, &.{"a: {b: c,\nd: e}\n"});
    try expectRefusedAll(error.DuplicateField, &.{"{a: 1,\n a: 2}\n"});
}

// ---- explicit keys ------------------------------------------------------------------------------------------------

test "a YAML scalar key behind `? ` is read" {
    try expectAll(&.{
        .{ "? a\n: b\n? c\nd: e\n? f\n", "{\"a\":\"b\",\"c\":null,\"d\":\"e\",\"f\":null}" },
        .{ "?\ta\n:\t1\n", "{\"a\":1}" },
        .{ "?\n  a\n: 1\n? # c\n  b\n# c\n: # c\n  2\n", "{\"a\":1,\"b\":2}" },
        .{ "? 'a\n\n  b'\n: 1\n? c\n  d\n: 2\n? |-\n    e\n    f\n: 3\n", "{\"a\\nb\":1,\"c d\":2,\"e\\nf\":3}" },
        // What follows the colon may be a collection, on its line or below.
        .{ "? a\n: - b\n  - c\n? d\n:\n- e\n? f\n: g: 1\n  h: 2\n", "{\"a\":[\"b\",\"c\"],\"d\":[\"e\"],\"f\":{\"g\":1,\"h\":2}}" },
        .{ "- ? a\n  : b\n  c: d\n- e\n", "[{\"a\":\"b\",\"c\":\"d\"},\"e\"]" },
        .{ "a: 1\n? b\n: |\n  c\n", "{\"a\":1,\"b\":\"c\\n\"}" },
    });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{ "? [a]\n: 1\n", "? {a: 1}\n", "? - a\n", "?\n- a\n", "? a: 1\n", "? \"a\": 1\n", "? ? a\n", "? !!binary aGk=\n: 1\n", "? &x a\n" });
    try expectRefusedAll(error.ExpectedMappingKey, &.{ "?\n: 1\n", "?\n", "a:\n  ?\nb: 1\n", "? a\n: b\n: c\n" });
    try expectRefusedAll(error.DuplicateField, &.{"a: 1\n? a\n: 2\n"});
    try expectRefusedAll(error.InvalidYamlIndentation, &.{"a: [b]\n  ? c\n"});
    try expectRefusedAll(error.UnexpectedToken, &.{"? a\n : b\n"});
}

// ---- !!binary -----------------------------------------------------------------------------------------------------

const Blobs = struct { a: zerde.ByteString, b: [2]u8, c: ?zerde.ByteString = null };

fn expectBlobs(a: []const u8, b: [2]u8, c: ?[]const u8, input: []const u8) !void {
    const got = try zerde.parseSlice(zerde.yaml, Blobs, allocator, input);
    defer zerde.free(allocator, got);
    try std.testing.expectEqualSlices(u8, a, got.a.bytes);
    try std.testing.expectEqualSlices(u8, &b, &got.b);
    try std.testing.expectEqual(c == null, got.c == null);
    if (c) |bytes| try std.testing.expectEqualSlices(u8, bytes, got.c.?.bytes);
}

test "a YAML !!binary scalar is base64 that byte fields take" {
    try expectBlobs("hello", "hi".*, null, "a: !!binary aGVsbG8=\nb: !!binary \"aGk=\"\n");
    try expectBlobs("hello", "hi".*, "\x00\xff", "a: !!binary |\n  aGVs\n  bG8=\nb: !!binary 'aG\n  k='\nc: !!binary\n  AP8=\n");
    try expectBlobs("hello", "hi".*, "hi", "{a: !!binary aGVs\n  bG8=, b: !!binary aGk=, c: !!binary\n # c\n aGk=}\n");
    try expectBlobs("hello", "hi".*, "", "a:\n  !!binary >\n   aGVsbG8=\nb: !!binary aGk=\nc: !!binary \"\"\n");
    try expectBlobs("", "hi".*, "", "a: !!binary\nb: !!binary aGk=\nc: !!binary # c\n");
    for ([_][]const u8{ "!!binary aGk=", "- !!binary aGk=\n", "--- # c\n!!binary\n|\n aGk=\n", "[!!binary aGk=, !!binary ]" }) |input| {
        var value = try zerde.value.parseSlice(zerde.yaml, allocator, input);
        defer value.deinit(allocator);
        const first = if (value == .array) value.array[0] else value;
        try std.testing.expectEqualStrings("hi", first.bytes.bytes);
    }

    // Bytes are no text, whatever they hold.
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, []const u8, allocator, "!!binary aGk="));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, enum { hi }, allocator, "!!binary aGk="));
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, u8, allocator, "!!binary aGk="));
    try std.testing.expectError(error.LengthMismatch, zerde.parseSlice(zerde.yaml, [3]u8, allocator, "!!binary aGk="));
    try expectRefusedAll(error.InvalidBytes, &.{ "!!binary aGk", "!!binary aGk==", "!!binary a-k=", "a: !!binary |\n  aGk=x\n", "[!!binary a]" });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{
        "!!binary aGk=: 1\n",
        "!!binary \"aGk=\": 1\n",
        "a: 1\n!!binary aGk=: 1\n",
        "a: !!binary aGk=: 1\n",
        "!!binary [a]\n",
        "!!binary {}\n",
        "a: !!binary\n  - b\n",
        "a: !!binary\n  b: c\n",
        "!!binary\n? a\n",
        "!!binary !!binary aGk=\n",
        "!!binary &x aGk=\n",
        "!!binaryx aGk=\n",
        "!<tag:yaml.org,2002:binary> aGk=\n",
        "[!!binary [a]]",
    });
}

test "a YAML !!binary node goes to the variant of bytes of an untagged union" {
    const Inner = union(enum) {
        bytes: zerde.ByteString,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Either = union(enum) {
        flag: bool,
        inner: Inner,
        pub const serde = .{ .union_repr = .untagged };
    };
    for ([_][]const u8{ "!!binary aGk=", "hi" }) |input| {
        const got = try zerde.parseSlice(zerde.yaml, Either, allocator, input);
        defer zerde.free(allocator, got);
        try std.testing.expectEqualStrings("hi", got.inner.bytes.bytes);
    }
    const Text = union(enum) {
        text: []const u8,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    try std.testing.expectError(error.UnexpectedType, zerde.parseSlice(zerde.yaml, Text, allocator, "!!binary aGk="));
}

test "the bytes of a YAML !!binary node are copied into the caller's memory" {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const got = try zerde.parseSliceAliased(zerde.yaml, struct { a: zerde.ByteString }, arena.allocator(), "a: !!binary aGk=\n");
    try std.testing.expectEqualStrings("hi", got.a.bytes);
}

// ---- the document marker ------------------------------------------------------------------------------------------

test "a YAML scalar or flow collection may follow `---` on its line" {
    try expectAll(&.{
        .{ "--- 1\n", "1" },
        .{ "---\ta\nb\n...\n", "\"a b\"" },
        .{ "--- |\n  a\n", "\"a\\n\"" },
        .{ "--- >-\na\nb\n", "\"a b\"" },
        .{ "--- \"a\nb\" # c\n", "\"a b\"" },
        .{ "--- [1,\n2]\n", "[1,2]" },
        .{ "# c\n--- {a: 1}\n", "{\"a\":1}" },
        .{ "--- # c\na: 1\n", "{\"a\":1}" },
    });
    try expectRefusedAll(error.InvalidYamlIndentation, &.{ "--- a: 1\n", "--- \"a\": 1\n", "--- - a\n", "--- ? a\n" });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{"--- [a]: 1\n"});
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{ "--- !!str a\n", "--- &x a\n", "--- 1\n--- 2\n", "a\n--- b\n" });
    try expectRefusedAll(error.InvalidYamlIndentation, &.{"--- [a]\nb: 1\n"});
}

test "a YAML !!binary scalar may follow `---` on its line" {
    for ([_][]const u8{ "--- !!binary \"aGk=\"\n", "--- !!binary aGk=\n", "--- !!binary |\n  aGk=\n", "--- !!binary\naGk=\n" }) |input| {
        const got = try zerde.parseSlice(zerde.yaml, zerde.ByteString, allocator, input);
        defer zerde.free(allocator, got);
        try std.testing.expectEqualStrings("hi", got.bytes);
    }
}

// ---- tabs ---------------------------------------------------------------------------------------------------------

test "a tab does not indent a YAML block collection behind `-`, `?` or `:`" {
    try expectRefusedAll(error.InvalidYamlIndentation, &.{ "-\t- 1\n", "- \t- 1\n", "-\ta: 1\n", "- \t\"a\": 1\n", "-\t? a\n", "? a\n:\t- b\n", "? a\n: \tb: 1\n" });
    try expectAll(&.{
        .{ "-\t-1\n- \t[a]\n-\t\"b\"\n", "[-1,[\"a\"],\"b\"]" },
        .{ "?\ta\n:\tb\n", "{\"a\":\"b\"}" },
    });
}

test "a YAML comment may stand behind a tab" {
    try expectAll(&.{.{ "\t# c\na:\n \t# c\n  b: 1\n\t# c\n", "{\"a\":{\"b\":1}}" }});
}

test "a fault of a YAML block scalar is reported at its line" {
    for ([_]struct { []const u8, usize }{ .{ "a: |\n     \n  one\n", 13 }, .{ "a: |\n  x\n \t\n", 10 } }) |case| {
        var diagnostic: zerde.Diagnostic = .{};
        try std.testing.expectError(error.InvalidYamlIndentation, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, case[0], &diagnostic, .{}, .{}));
        try std.testing.expectEqual(@as(?usize, case[1]), diagnostic.location.offset);
    }
}

test "YAML refuses what follows a scalar key behind `? `, and a `:` that is not at its column" {
    try expectRefusedAll(error.UnexpectedToken, &.{"? \"a\" b\n: 1\n"});
    try expectRefusedAll(error.InvalidYamlIndentation, &.{ "? \"a\"\n : b\n", "? a\n:b\n" });
}

test "a YAML !!binary without a scalar is empty in a flow collection, and takes no line of its parent" {
    const got = try zerde.parseSlice(zerde.yaml, struct { a: zerde.ByteString, b: u8 }, allocator, "a: !!binary |\nb: 1\n");
    defer zerde.free(allocator, got);
    try std.testing.expectEqual(@as(usize, 0), got.a.bytes.len);
    for ([_][]const u8{ "[!!binary , !!binary]", "{a: !!binary, b: !!binary }" }) |input| {
        var value = try zerde.value.parseSlice(zerde.yaml, allocator, input);
        defer value.deinit(allocator);
        const first = if (value == .array) value.array[0] else value.object[0].value;
        try std.testing.expectEqualStrings("", first.bytes.bytes);
    }
}

test "a YAML block scalar takes one indentation indicator, ends at a marker, and counts its widest blank line" {
    try expectRefusedAll(error.UnexpectedToken, &.{"a: |12\n  one\n"});
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{"|\none\n---\n"});
    try expectRefusedAll(error.InvalidYamlIndentation, &.{"a: |\n     \n \n   one\n"});
}

test "a repeated key of a YAML flow mapping is reported at its place" {
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.DuplicateField, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, "a: {b: 1,\n  c: 1, b: 2}\n", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?usize, 18), diagnostic.location.offset);
}

test "a YAML !!binary node goes to a variant that is a byte array" {
    const Either = union(enum) {
        fixed: [2]u8,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const got = try zerde.parseSlice(zerde.yaml, Either, allocator, "!!binary aGk=");
    try std.testing.expectEqualStrings("hi", &got.fixed);
}

test "a YAML flow collection is refused as a key wherever it stands" {
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{
        "[a]: 1\n",
        "{a: 1}: 2\n",
        "k:\n  [a]: 1\n",
        "- [a]: 1\n",
        "a: 1\n[b]: 2\n",
        "- a: 1\n  {b: c} : 2\n",
        "a: 1\n[b,\n  c]: 2\n",
    });
    try expectRefusedAll(error.UnexpectedToken, &.{"[a]:1\n"});
    try expectRefusedAll(error.InvalidYamlIndentation, &.{ "a: 1\n[b]\n", "a: 1\n{}\n" });
    try expectRefusedAll(error.InvalidYamlFlowMapping, &.{"{\"a\":#b}\n"});
}

test "the indentation indicator of a YAML root block scalar counts from column 0" {
    try expectAll(&.{
        .{ "|2\n    one\n  two\n", "\"  one\\ntwo\\n\"" },
        .{ "--- |1\n  one\n", "\" one\\n\"" },
        .{ ">1-\n one\n", "\"one\"" },
    });
}

// DEL, the C1 controls but NEL, U+FFFE and U+FFFF: the characters that YAML 1.2.2 section 5.1 takes only in quotes.
const quoted_only = [_][]const u8{ "\x7f", "\u{80}", "\u{9f}", "\u{fffe}", "\u{ffff}" };

test "YAML holds a character that it cannot hold plain in a quoted scalar, and nowhere else" {
    const all = "\x7f\u{80}\u{9f}\u{fffe}\u{ffff}";
    // Far enough into the input for the vector scan.
    const long = &@as([100]u8, @splat('x'));
    const Doc = struct { a: []const u8 };
    for ([_][2][]const u8{
        .{ "a: \"" ++ all ++ "\"\n", all },
        .{ "a: '" ++ all ++ "'\n", all },
        .{ "a: \"" ++ long ++ all ++ long ++ "\"\n", long ++ all ++ long },
        .{ "a: \"\x7f\n  \u{80}\"\n", "\x7f \u{80}" },
        .{ "\"a\": \"\x7f\" # plain\n", "\x7f" },
        .{ "{a: \"\x7f\"}\n", "\x7f" },
        // NEL, U+FEFF, and other characters whose UTF-8 starts as one of the refused ones does.
        .{ "a: x\u{85}\u{a0}\u{feff}\u{f000}\u{fffd}y\n", "x\u{85}\u{a0}\u{feff}\u{f000}\u{fffd}y" },
        .{ "a: " ++ long ++ "\u{a0}\u{f000}" ++ long ++ "\n", long ++ "\u{a0}\u{f000}" ++ long },
    }) |case| {
        const read = try zerde.parseSlice(zerde.yaml, Doc, allocator, case[0]);
        defer zerde.free(allocator, read);
        try std.testing.expectEqualStrings(case[1], read.a);
    }
    for (quoted_only) |character| {
        for ([_][]const u8{ "a: x{s}\n", "{s}: 1\n", "a: [x{s}]\n", "a: |\n  {s}\n", "a: 1 # {s}\n", "# {s}\n", "a: \"{s}\"\nb: {s}\n", "a: x\n  {s}\n", "a: \"x\" #{s}\n", "a: x{s}\nb: \"y\"\n", long ++ ": {s}\n" }) |shape| {
            const source = try std.mem.replaceOwned(u8, allocator, shape, "{s}", character);
            defer allocator.free(source);
            try expectRefusedAll(error.InvalidYamlCharacter, &.{source});
        }
    }
    // The first one outside quotes is reported.
    var diagnostic: zerde.Diagnostic = .{};
    try std.testing.expectError(error.InvalidYamlCharacter, zerde.parseSliceWithDiagnostics(zerde.yaml, struct {}, allocator, "a: \"\x7f\"\nb: \x7f\nc: \x7f\n", &diagnostic, .{}, .{}));
    try std.testing.expectEqual(@as(?usize, 10), diagnostic.location.offset);
}

test "the YAML writer escapes what a plain scalar cannot hold, in keys and values" {
    for (quoted_only) |character| {
        const text = try std.mem.concat(allocator, u8, &.{ "x", character, "y" });
        defer allocator.free(text);
        var map: std.Io.Writer.Allocating = .init(allocator);
        defer map.deinit();
        try std.json.Stringify.value(text, .{}, &map.writer);
        const json = try std.mem.concat(allocator, u8, &.{ "{", map.written(), ":", map.written(), "}" });
        defer allocator.free(json);

        var value = try zerde.value.parseSlice(zerde.json, allocator, json);
        defer value.deinit(allocator);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serialize(zerde.yaml, &out.writer, value);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), character) == null);
        var back = try zerde.value.parseSlice(zerde.yaml, allocator, out.written());
        defer back.deinit(allocator);
        try std.testing.expect(value.eql(back));

        out.clearRetainingCapacity();
        try zerde.serialize(zerde.yaml, &out.writer, .{ .x = @as([]const u8, text) });
        try std.testing.expect(std.mem.indexOf(u8, out.written(), character) == null);
    }
}
