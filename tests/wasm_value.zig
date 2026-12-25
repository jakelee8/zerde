//! Compiled for wasm32-freestanding by `zig build test`: a dynamic `Value` in each format, and a typed struct in BSON, whose writer
//! builds its document in memory of its own. Neither may need an allocator that this target does not have.

const std = @import("std");
const zerde = @import("zerde");

const Named = struct { name: []const u8, list: []const u32 };

export fn transcode(input: [*]const u8, len: usize, output: [*]u8, room: usize, format: u8) usize {
    const allocator = std.heap.page_allocator;
    var value = zerde.value.parseSlice(zerde.json, allocator, input[0..len]) catch return 0;
    defer value.deinit(allocator);
    var out: std.Io.Writer = .fixed(output[0..room]);
    inline for (.{ zerde.json, zerde.toml, zerde.yaml, zerde.zon, zerde.cbor, zerde.bson, zerde.msgpack }, 0..) |Format, index| {
        if (format == index) write(Format, &out, value) catch return 0;
    }
    return out.end;
}

/// JSON has no default for the bytes that a `Value` can hold, so its write takes the choice.
fn write(comptime Format: type, out: *std.Io.Writer, value: zerde.Value) !void {
    if (Format == zerde.json) return zerde.value.serializeWith(std.heap.page_allocator, Format, out, value, .{ .bytes = .list });
    try zerde.value.serialize(Format, out, value);
}

export fn typed(output: [*]u8, room: usize) usize {
    var out: std.Io.Writer = .fixed(output[0..room]);
    zerde.serialize(zerde.bson, &out, Named{ .name = "a", .list = &.{ 1, 2 } }) catch return 0;
    return out.end;
}
