//! A read with a diagnostic takes the same roots.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    var diagnostic: zerde.Diagnostic = .{};
    _ = try zerde.parseSliceWithDiagnostics(zerde.toml, bool, std.testing.allocator, "", &diagnostic, .{}, .{});
}
