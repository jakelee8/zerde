//! TOML writes a list of structs as an array of tables, which cannot stand in another list.
const std = @import("std");
const zerde = @import("zerde");

const Row = struct { x: u8 };
const Grid = struct { rows: []const []const Row };

test "toml write" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.toml, &writer, Grid{ .rows = &.{} });
}
