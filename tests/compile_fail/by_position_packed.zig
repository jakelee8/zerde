//! A packed struct is one integer and has no members to put in an array.
const zerde = @import("zerde");

const Bad = packed struct(u8) {
    a: u8,
    pub const serde = .{ .struct_repr = .array };
};

test "wire layout" {
    _ = zerde.wire.Wire(Bad);
}
