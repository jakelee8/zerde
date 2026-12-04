//! A list option written without `&` is a tuple, which a read cannot search: the error says to write `&.{...}`.
const zerde = @import("zerde");

test "allowed_key_kinds as a tuple" {
    const bytes = [_]u8{ 0xa1, 0x61, 'x', 0x00 };
    _ = zerde.cbor.parseSliceWith(struct { a: ?u8 = null }, @import("std").testing.allocator, &bytes, .{}, .{ .allowed_key_kinds = .{.text} }) catch {};
}
