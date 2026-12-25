//! The YAML test suite, https://github.com/yaml/yaml-test-suite, tag `data-2022-01-17`, MIT (`corpus/yaml_suite/LICENSE`).
//!
//! `corpus/yaml_suite` holds the cases that count for this reader: those whose event list has no anchor, alias, second
//! document, collection as a key or tag but `!!binary`, and whose text has no directive. A valid case gives the value of its
//! JSON file, and an invalid one is refused. `differences` lists the cases where the reader does otherwise on purpose.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

const Difference = struct {
    /// Why the reader differs.
    reason: []const u8,
    ids: []const []const u8,
    /// What a read of each case gives: an error, or the value of this JSON.
    gives: union(enum) { refusal: anyerror, value: []const u8 },
};

const differences = [_]Difference{
    .{
        .reason = "a pair inside a flow sequence stays refused",
        .ids = &.{ "87E4", "8UDB", "CFD4", "CT4Q", "L9U5", "LQZ7", "QF4Y" },
        .gives = .{ .refusal = error.UnsupportedYamlFeature },
    },
    .{
        .reason = "an empty key is a null, and a key is text",
        .ids = &.{ "2JQS", "DFF7", "FRK4", "NHX8", "S3PD", "SM9W-01", "UKK6-00" },
        .gives = .{ .refusal = error.ExpectedMappingKey },
    },
    .{
        .reason = "a tab before the first node on a line is refused, as PyYAML refuses it",
        .ids = &.{ "6CA3", "DK95-00", "Q5MG" },
        .gives = .{ .refusal = error.InvalidYamlIndentation },
    },
    // A block scalar ends in a line break only where the text has one (`b-chomped-last`, 8.1.1.2), as PyYAML reads it. The
    // suite's JSON adds one at the end of a text that has none.
    .{ .reason = "the text ends without a line break", .ids = &.{"JEF9-02"}, .gives = .{ .value = "[\"\"]" } },
    .{ .reason = "the text ends without a line break", .ids = &.{"L24T-01"}, .gives = .{ .value = "{\"foo\":\"x\\n \"}" } },
};

/// The one valid case with a tag that is read: `!!binary` gives the bytes, where the suite's JSON holds their base64 text.
const binary_case = "565N";

/// A valid case for which the suite has no JSON and which is read: the value that its events state.
const without_json = .{ "4ABK", "{\"unquoted\":\"separate\",\"http://foo.com\":null,\"omitted value\":null}" };

/// Every id that this file names, so that a name that no case has is seen.
pub const named = blk: {
    var ids: []const []const u8 = &.{ binary_case, without_json[0] };
    for (differences) |difference| ids = ids ++ difference.ids;
    break :blk ids;
};

fn differenceOf(id: []const u8) ?Difference {
    for (differences) |difference| {
        for (difference.ids) |listed| if (std.mem.eql(u8, id, listed)) return difference;
    }
    return null;
}

pub fn expectValid(id: []const u8, yaml: []const u8, json: ?[]const u8) !void {
    if (differenceOf(id)) |difference| return switch (difference.gives) {
        .refusal => |refusal| std.testing.expectError(refusal, zerde.value.parseSlice(zerde.yaml, allocator, yaml)),
        .value => |expected| {
            // A difference that is one no more has to leave the list.
            try std.testing.expect(!try reads(yaml, json.?));
            try std.testing.expect(try reads(yaml, expected));
        },
    };
    if (std.mem.eql(u8, id, binary_case)) return expectBinary(yaml, json.?);
    try std.testing.expect(try reads(yaml, if (std.mem.eql(u8, id, without_json[0])) without_json[1] else json.?));
}

pub fn expectInvalid(yaml: []const u8) !void {
    var value = zerde.value.parseSlice(zerde.yaml, allocator, yaml) catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    value.deinit(allocator);
    return error.AcceptedInvalidYaml;
}

/// Whether `yaml` reads as the value of `json`. The members of an object may come in any order.
fn reads(yaml: []const u8, json: []const u8) !bool {
    var got = try zerde.value.parseSlice(zerde.yaml, allocator, yaml);
    defer got.deinit(allocator);
    // The JSON of an empty stream is an empty file.
    const text = std.mem.trim(u8, json, " \r\n\t");
    var expected: zerde.Value = if (text.len == 0) .null else try zerde.value.parseSlice(zerde.json, allocator, text);
    defer expected.deinit(allocator);
    return same(got, expected);
}

fn same(a: zerde.Value, b: zerde.Value) bool {
    switch (a) {
        .array => |items| {
            if (b != .array or b.array.len != items.len) return false;
            for (items, b.array) |x, y| if (!same(x, y)) return false;
            return true;
        },
        .object => |entries| {
            if (b != .object or b.object.len != entries.len) return false;
            for (entries) |entry| {
                const other = for (b.object) |candidate| {
                    if (std.mem.eql(u8, entry.key.bytes, candidate.key.bytes)) break candidate.value;
                } else return false;
                if (!same(entry.value, other)) return false;
            }
            return true;
        },
        else => return a.eql(b),
    }
}

fn expectBinary(yaml: []const u8, json: []const u8) !void {
    const Images = struct { canonical: zerde.ByteString, generic: zerde.ByteString, description: []const u8 };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const got = try zerde.parseSlice(zerde.yaml, Images, arena.allocator(), yaml);
    const text = try zerde.parseSlice(zerde.json, struct { canonical: []const u8 }, arena.allocator(), json);
    const bytes = try arena.allocator().alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(text.canonical));
    try std.base64.standard.Decoder.decode(bytes, text.canonical);
    try std.testing.expectEqualSlices(u8, bytes, got.canonical.bytes);
    try std.testing.expectEqualSlices(u8, bytes, got.generic.bytes);
}
