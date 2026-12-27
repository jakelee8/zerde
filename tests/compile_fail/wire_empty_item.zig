//! A span of items without size names no memory, so how many there were would be lost.
const zerde = @import("zerde");

const Empty = struct {};
const Holder = struct { items: []const Empty };

test "wire sizes" {
    _ = comptime zerde.wire.sizes(.{ .whole = zerde.json }, Holder, .{ .deny_unknown_fields = true }, .{ .limits = .{ .max_items = 8 } });
}
