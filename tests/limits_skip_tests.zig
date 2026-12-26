//! The items, the strings and the containers of a member that no field declares count for the limits too.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("limits_support.zig");
const encode = support.encode;
const expectAt = support.expectAt;
const formats = support.formats;
const doc = support.doc;

test "the items, the strings and the depth of a skipped member count too" {
    const Nothing = struct {};
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, doc);
            defer out.deinit();
            try expectAt(f.format, Nothing, out.written(), .{ .max_items = f.items }, .{ .max_items = f.items - 1 }, error.TooManyItems);
            try expectAt(f.format, Nothing, out.written(), .{ .max_string_len = 5 }, .{ .max_string_len = 5 - 1 }, error.StringTooLong);
            // A TOML read bounds what it skips by the arrays and inline tables of the document alone.
            const depth = if (f.format == zerde.toml) 2 else 3;
            try expectAt(f.format, Nothing, out.written(), .{ .max_depth = depth }, .{ .max_depth = depth - 1 }, f.too_deep);
        }
    }
}

test "a skipped map counts its keys and values, and holds its keys to max_string_len" {
    const Nested = struct { m: struct { abcdef: u8 } };
    inline for (formats) |f| {
        if (f.format != zerde.bin) {
            var out = try encode(f.format, Nested{ .m = .{ .abcdef = 1 } });
            defer out.deinit();
            try expectAt(f.format, struct {}, out.written(), .{ .max_items = 5 }, .{ .max_items = 4 }, error.TooManyItems);
            try expectAt(f.format, struct {}, out.written(), .{ .max_string_len = 6 }, .{ .max_string_len = 5 }, error.StringTooLong);
        }
    }
}
