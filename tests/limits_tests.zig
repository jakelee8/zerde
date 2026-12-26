//! `limits` of a read config, the same four in every format: an input at each limit is read, and one above it is refused.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("limits_support.zig");
const allocator = support.allocator;
const encode = support.encode;
const read = support.read;
const expectAt = support.expectAt;
const formats = support.formats;
const Doc = support.Doc;
const doc = support.doc;

test "max_depth, max_items and max_string_len hold in every format" {
    inline for (formats) |f| {
        var out = try encode(f.format, doc);
        defer out.deinit();
        try expectAt(f.format, Doc, out.written(), .{ .max_depth = f.depth }, .{ .max_depth = f.depth - 1 }, f.too_deep);
        try expectAt(f.format, Doc, out.written(), .{ .max_items = f.items }, .{ .max_items = f.items - 1 }, error.TooManyItems);
        try expectAt(f.format, Doc, out.written(), .{ .max_string_len = 5 }, .{ .max_string_len = 5 - 1 }, error.StringTooLong);
    }
}

test "a key counts for max_string_len" {
    const Keyed = struct { abcdef: u8 };
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, Keyed{ .abcdef = 1 });
            defer out.deinit();
            try expectAt(f.format, Keyed, out.written(), .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
        }
    }
}

test "max_input_bytes bounds a read from a reader, and no slice" {
    inline for (formats) |f| {
        var out = try encode(f.format, doc);
        defer out.deinit();
        const input = out.written();
        try std.testing.expectEqual(f.bytes, input.len);
        var reader: std.Io.Reader = .fixed(input);
        const got = try zerde.deserializeWith(f.format, Doc, allocator, &reader, .{}, .{ .limits = .{ .max_input_bytes = f.bytes } });
        zerde.free(allocator, got);
        var long: std.Io.Reader = .fixed(input);
        try std.testing.expectError(error.StreamTooLong, zerde.deserializeWith(f.format, Doc, allocator, &long, .{}, .{ .limits = .{ .max_input_bytes = f.bytes - 1 } }));
        try read(f.format, Doc, input, .{ .max_input_bytes = f.bytes - 1 });
    }
}

test "a limit stated in a typed read config holds" {
    var out = try encode(zerde.msgpack, doc);
    defer out.deinit();
    const config: zerde.msgpack.ReadConfig = .{ .limits = .{ .max_items = 7 } };
    try std.testing.expectError(error.TooManyItems, zerde.parseSliceWith(zerde.msgpack, Doc, allocator, out.written(), .{}, config));
}

test "every kind of value the binary format reads counts for max_items" {
    const Kinds = struct { a: bool, b: f32, c: ?u8, d: zerde.Timestamp, e: [2]u8, f: []const u8, g: u8 };
    var out = try encode(zerde.bin, Kinds{ .a = true, .b = 1, .c = null, .d = .{ .nanoseconds = 1 }, .e = .{ 1, 2 }, .f = "x", .g = 1 });
    defer out.deinit();
    try expectAt(zerde.bin, Kinds, out.written(), .{ .max_items = 8 }, .{ .max_items = 7 }, error.TooManyItems);
}
