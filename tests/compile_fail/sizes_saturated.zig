//! A recursive type whose lists have a `max_len` multiplies it once for each level: a resumable read, which copies each string,
//! has no size where only that product bounds the strings.
const zerde = @import("zerde");

const Tree = struct {
    name: []const u8,
    kids: []const Tree,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 }, .kids = .{ .max_len = 4 } } };
};

test "sizes" {
    _ = comptime zerde.wire.sizes(.resumable, Tree, .{}, .{ .mode = .strict });
}
