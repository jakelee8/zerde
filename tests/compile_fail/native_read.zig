//! An item of one format's own is read from that format alone.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { ext: zerde.msgpack.Ext };

test "typed read" {
    _ = try zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "\xa0");
}
