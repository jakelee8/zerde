//! A lenient read takes the map of a struct by position, whose unknown members would cost without limit.
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    pub const serde = .{ .struct_repr = .array };
};

test "a size" {
    _ = comptime zerde.wire.sizes(.{ .whole = zerde.cbor }, Bad, .{}, .{ .limits = .{ .max_items = 8 } });
}
