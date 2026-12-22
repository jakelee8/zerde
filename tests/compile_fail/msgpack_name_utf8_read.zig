//! A declared name is matched against a key without a check, so it must be UTF-8.
const std = @import("std");
const zerde = @import("zerde");

const Named = struct {
    @"\xff": u8 = 0,
};

test "typed read" {
    _ = try zerde.msgpack.parseSlice(Named, std.testing.allocator, "");
}
