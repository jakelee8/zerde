//! A wire read takes CBOR or JSON.
const std = @import("std");
const zerde = @import("zerde");

test "decode" {
    var output: [8]u8 = undefined;
    var scratch: [64]u8 = undefined;
    _ = try zerde.wire.decode(zerde.toml, struct { a: u8 }, &output, &scratch, 0, "", .{}, .{});
}
