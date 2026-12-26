//! A resumable read takes CBOR, so no size of one holds a `json.Raw`.
const zerde = @import("zerde");

const Bad = struct {
    item: zerde.json.Raw,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .item = .{ .max_len = 16 } } };
};

test "size" {
    _ = comptime zerde.wire.sizes(.resumable, Bad, .{}, .{ .mode = zerde.cbor.Mode.strict });
}
