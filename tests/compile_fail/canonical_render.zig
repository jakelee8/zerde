//! A resumable render cannot write canonical JSON: it would have to buffer each map.
const zerde = @import("zerde");

test "canonical render" {
    var render = zerde.resumable.Render(.{ .canonical = true }).init();
    _ = &render;
}
