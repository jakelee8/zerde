//! A struct with many fields and long names, renamed by the call, compiles within a small comptime budget.

const std = @import("std");
const zerde = @import("zerde");
const allocator = std.testing.allocator;

// ---- Large structs compile -----------------------------------------------------------------------------------------------------

/// A struct of `count` optional integers with names of 40 bytes, in camel case.
fn WideStruct(comptime count: usize) type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var names: [count][]const u8 = undefined;
        for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("aFieldWithALongNameInCamelCaseNumber{d:0>4}", .{i});
        const types: [count]type = @splat(?u32);
        return @Struct(.auto, null, &names, &types, &@splat(.{}));
    }
}

test "a struct of 150 long names with rename_all is read and written in every format" {
    const Wide = WideStruct(150);
    var value: Wide = undefined;
    inline for (@typeInfo(Wide).@"struct".field_names, 0..) |name, i| @field(value, name) = i;
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serializeWith(Format, &out.writer, value, .{ .rename_all = .snake_case }, .{});
        try std.testing.expectEqual(value, try zerde.parseSliceWith(Format, Wide, allocator, out.written(), .{ .rename_all = .snake_case }, .{}));
    }
}
