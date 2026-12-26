//! A sorted map is a map of its keys, so it has no members to list.
const zerde = @import("zerde");

test "refused" {
    _ = comptime zerde.reflect.fields(zerde.SortedMap(u8), .{});
}
