//! A depth above the bound of the container stacks, in a size.
const zerde = @import("zerde");

test "refused" {
    _ = zerde.wire.maxArenaSize(zerde.json, u8, .{}, .{ .limits = .{ .max_depth = 129 } });
}
