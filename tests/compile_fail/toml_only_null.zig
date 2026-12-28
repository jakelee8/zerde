//! Every value of the field is a null, and a default does not change what a write puts out.
const std = @import("std");
const zerde = @import("zerde");
const Nothing = union(enum) {
    nothing: void,
    pub const serde = .{ .union_repr = .untagged };
};
const Doc = struct { x: Nothing = .nothing };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, Doc{ .x = .nothing });
}
