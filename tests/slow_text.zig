//! The slow tests of long and hostile text. They have a file of their own because `zig build` runs files in parallel and the tests of one file in sequence.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const WireEffect = support.WireEffect;
const expectWindows = support.expectWindows;
const Resumed = support.Resumed;
const expectWritesBack = support.expectWritesBack;
const secondsOf = support.secondsOf;

const ResumedCbor = struct {
    text: []const u8,
    blob: zerde.ByteString,
    raw: zerde.cbor.Raw,
    nested: []const []const WireEffect,
};

/// Pieces of text that a writer must quote or escape, or that a reader could take for something else.
const hostile_fragments = [_][]const u8{
    "",     " ",    "  ",  "\t", "\n", "\r",  "\"",   "'",   "''", "\\",   "- ",   "-",    "? ",     ": ",       ":",        " #",     "#",
    "&",    "*",    "!",   "|",  ">",  "%",   "@",    "`",   "=",  "{",    "}",    "[",    "]",      ",",        "...",      "---",    "~",
    "null", "true", "yes", "on", "1",  "0x1", ".inf", "1e5", "a",  "\x00", "\x1b", "\x7f", "\u{85}", "\u{2028}", "\u{feff}", "\u{e9}",
};

test "a short number that needs a long power costs little in every text format, at any float width" {
    // `std.fmt.parseFloat` takes some 2.7 ms for one of these in ReleaseFast, so the 32,000 here would take more than a minute.
    const count = 8000;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    for (0..count) |index| try list.appendSlice(allocator, if (index == 0) "1e-4900" else ",1e-4900");
    const Call = struct {
        items: []const u8,
        pub fn run(self: @This()) !void {
            inline for (.{
                .{ zerde.json, "{\"x\":[", "]}" }, .{ zerde.toml, "x = [", "]\n" }, .{ zerde.yaml, "x: [", "]\n" }, .{ zerde.zon, ".{ .x = .{", "} }" },
            }) |case| {
                const input = try std.mem.concat(allocator, u8, &.{ case[1], self.items, case[2] });
                defer allocator.free(input);
                const value = try zerde.parseSlice(case[0], struct { x: []const f128 }, allocator, input);
                defer zerde.free(allocator, value);
                try std.testing.expectEqual(@as(f128, 1e-4900), value.x[count - 1]);
            }
        }
    };
    try std.testing.expect(try secondsOf(Call{ .items = list.items }) < 30);
}

test "a long string, byte string and Raw are written in pieces that never split an escape or a code point apart from the window" {
    // 6,000 bytes of text with every kind of escape and multi-byte characters, in runs.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    const parts = [_][]const u8{ "plain text ", "quote \" and slash \\ ", "tab\t newline\n bell\x07 ", "caf\xc3\xa9 ", "\xe2\x82\xac euro ", "\xf0\x9f\x98\x80 face " };
    var at: usize = 0;
    while (text.items.len < 6000) : (at += 1) try text.appendSlice(allocator, parts[at % parts.len]);
    var blob: [1001]u8 = undefined;
    for (&blob, 0..) |*byte, index| byte.* = @intCast((index * 7 + 3) % 256);
    const numbers = [_]i64{ 1, -2, 300, std.math.maxInt(i64), std.math.minInt(i64) };
    const raw_json = "{ \"a\" : [1, 2, 3], \"b\": \"x\\ny\" }";
    const value: Resumed = .{ .text = text.items, .blob = .{ .bytes = &blob }, .tail = "t\"", .raw = .{ .bytes = raw_json }, .numbers = &numbers };
    // Text as bytes needs UTF-8 for JSON; base64 and base64url for the rest.
    var utf8_blob: [10]u8 = "0123456789".*;
    const as_text: Resumed = .{ .text = text.items, .blob = .{ .bytes = &utf8_blob }, .raw = .{ .bytes = raw_json }, .numbers = &numbers };
    try expectWindows(zerde.json, Resumed, as_text, .{ .bytes = .string }, .{});
    inline for (.{ zerde.BytesEncoding.base64, zerde.BytesEncoding.base64url }) |encoding| {
        try expectWindows(zerde.json, Resumed, value, .{ .bytes = encoding }, .{});
        // Blobs of every length mod 3, from empty.
        inline for (.{ 0, 1, 2, 3, 4, 5 }) |length| {
            var short = value;
            short.blob = .{ .bytes = blob[0..length] };
            try expectWindows(zerde.json, Resumed, short, .{ .bytes = encoding }, .{});
        }
    }
    const cbor_value: ResumedCbor = .{
        .text = text.items,
        .blob = .{ .bytes = &blob },
        .raw = .{ .bytes = &.{ 0xa2, 0x61, 'a', 0x83, 1, 2, 3, 0x61, 'b', 0x61, 'x' } },
        .nested = &.{ &.{ .noop, .{ .delete = .{ .bytes = "gone" } } }, &.{}, &.{.noop} },
    };
    try expectWindows(zerde.cbor, ResumedCbor, cbor_value, .{}, .{});
    try expectWindows(zerde.cbor, ResumedCbor, cbor_value, .{}, .{ .deterministic = true });
    // Text of every length around the 1, 2 and 4 byte heads of CBOR, in a window that holds only a head and a little.
    inline for (.{ 0, 23, 24, 255, 256, 3000 }) |length| {
        var sized = cbor_value;
        sized.text = text.items[0..length];
        try expectWindows(zerde.cbor, ResumedCbor, sized, .{}, .{});
    }
}

test "hostile strings round-trip as TOML and YAML values and keys" {
    for (hostile_fragments) |first| {
        for (hostile_fragments) |second| {
            const text = try std.mem.concat(allocator, u8, &.{ first, second });
            defer allocator.free(text);
            const Doc = struct { v: []const u8, l: []const []const u8 };
            const doc: Doc = .{ .v = text, .l = &.{ text, text } };
            try expectWritesBack(zerde.toml, Doc, doc, .{});
            try expectWritesBack(zerde.yaml, Doc, doc, .{});
            try expectWritesBack(zerde.yaml, []const u8, text, .{});

            inline for (.{ zerde.toml, zerde.yaml }) |Format| {
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try Format.writeKey(&out.writer, text);
                try out.writer.writeAll(if (Format == zerde.toml) " = 1\n" else ": 1\n");
                var value = zerde.value.parseSlice(Format, allocator, out.written()) catch |err| {
                    std.debug.print("{s} for key: {f}\n", .{ @errorName(err), std.zig.fmtString(out.written()) });
                    return err;
                };
                defer value.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 1), value.object.len);
                try std.testing.expectEqualStrings(text, value.object[0].key.bytes);
            }
        }
    }
}
