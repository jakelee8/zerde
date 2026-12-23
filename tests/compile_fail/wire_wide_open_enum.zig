//! Every number of the tag type is a value of a non-exhaustive enum, and the wire has integers of at most 64 bits.
const zerde = @import("zerde");

const Wide = enum(u128) { a = 1, _ };

test "wire layout" {
    _ = zerde.wire.Wire(Wide);
}
