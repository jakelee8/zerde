//! The public writer of an integer takes no other type.
const std = @import("std");
const zerde = @import("zerde");
test "write" {
    var buffer: [8]u8 = undefined;
    _ = try zerde.bson.encodeInteger(&buffer, true);
}
