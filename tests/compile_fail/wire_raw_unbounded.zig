//! A lenient read applies `max_string_len` to each string inside a `Raw` and not to the item, so it does not bound the item.
const zerde = @import("zerde");

const Bad = struct {
    item: zerde.cbor.Raw,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "size" {
    _ = comptime zerde.wire.sizes(.{ .whole = zerde.cbor }, Bad, .{}, .{ .limits = .{ .max_string_len = 64 } });
}
