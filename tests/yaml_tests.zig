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
    try expectRefusedAll(error.ExpectedMappingKey, &.{ "a: {: 1}\n", "a: {? : 1}\n" });
    try expectRefusedAll(error.UnsupportedYamlFeature, &.{ "a: {[b]: 1}\n", "a: {{}: 1}\n", "a: {? [b]: 1}\n", "a: {!!str b: 1}\n", "a: {&x b: 1}\n", "a: {b: *x}\n", "a: {!!binary aGk=: 1}\n" });
    try expectRefusedAll(error.DuplicateField, &.{"a: {b: 1, \"b\": 2}\n"});
    try expectRefusedAll(error.UnexpectedToken, &.{ "{a: 1}: 2\n", "a: {b: 1} c\n" });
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
