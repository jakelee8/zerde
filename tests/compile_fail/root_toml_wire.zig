//! A read into a wire layout takes the same roots.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    var output: [8]u8 = undefined;
    var scratch: [64]u8 = undefined;
    _ = try zerde.wire.decode(zerde.toml, u32, &output, &scratch, 0, "", .{}, .{});
}
