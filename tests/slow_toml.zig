//! The slow tests of TOML. They have a file of their own because `zig build` runs files in parallel and the tests of one file in sequence.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;

test "TOML tables of 80,000 keys find a repeated key and take under a second" {
    try support.expectLargeTable(zerde.toml, " = ");
}

test "a TOML dotted key of 200,000 parts parses and is freed" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (0..200_000) |_| try input.appendSlice(allocator, "a.");
    try input.appendSlice(allocator, "a = 1\nb = 2\n");
    const doc = try zerde.parseSlice(zerde.toml, struct { b: u8 }, allocator, input.items);
    try std.testing.expectEqual(@as(u8, 2), doc.b);
}
