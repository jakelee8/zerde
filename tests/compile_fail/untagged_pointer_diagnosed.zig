//! A read with diagnostics of an untagged union that reaches itself through a pointer ends at the rule too: what the
//! diagnostic asks of a union follows no pointer.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    again: *const Bad,
    flag: bool,
    pub const serde = .{ .union_repr = .untagged };
};

test "refused" {
    var diagnostic: zerde.Diagnostic = .{};
    _ = zerde.parseSliceWithDiagnostics(zerde.json, struct { v: Bad }, std.testing.allocator, "{}", &diagnostic, .{}, .{}) catch {};
}
