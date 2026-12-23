//! Structs with many fields and long names compile within a small comptime budget.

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

test "a struct of 60 long names that declares rename_all is read and written in every format" {
    // A declared type cannot be generated, so the fields are spelled out.
    const Wide = struct {
        aFieldWithALongNameInCamelCaseNumber00: u32 = 0,
        aFieldWithALongNameInCamelCaseNumber01: u32 = 1,
        aFieldWithALongNameInCamelCaseNumber02: u32 = 2,
        aFieldWithALongNameInCamelCaseNumber03: u32 = 3,
        aFieldWithALongNameInCamelCaseNumber04: u32 = 4,
        aFieldWithALongNameInCamelCaseNumber05: u32 = 5,
        aFieldWithALongNameInCamelCaseNumber06: u32 = 6,
        aFieldWithALongNameInCamelCaseNumber07: u32 = 7,
        aFieldWithALongNameInCamelCaseNumber08: u32 = 8,
        aFieldWithALongNameInCamelCaseNumber09: u32 = 9,
        aFieldWithALongNameInCamelCaseNumber10: u32 = 10,
        aFieldWithALongNameInCamelCaseNumber11: u32 = 11,
        aFieldWithALongNameInCamelCaseNumber12: u32 = 12,
        aFieldWithALongNameInCamelCaseNumber13: u32 = 13,
        aFieldWithALongNameInCamelCaseNumber14: u32 = 14,
        aFieldWithALongNameInCamelCaseNumber15: u32 = 15,
        aFieldWithALongNameInCamelCaseNumber16: u32 = 16,
        aFieldWithALongNameInCamelCaseNumber17: u32 = 17,
        aFieldWithALongNameInCamelCaseNumber18: u32 = 18,
        aFieldWithALongNameInCamelCaseNumber19: u32 = 19,
        aFieldWithALongNameInCamelCaseNumber20: u32 = 20,
        aFieldWithALongNameInCamelCaseNumber21: u32 = 21,
        aFieldWithALongNameInCamelCaseNumber22: u32 = 22,
        aFieldWithALongNameInCamelCaseNumber23: u32 = 23,
        aFieldWithALongNameInCamelCaseNumber24: u32 = 24,
        aFieldWithALongNameInCamelCaseNumber25: u32 = 25,
        aFieldWithALongNameInCamelCaseNumber26: u32 = 26,
        aFieldWithALongNameInCamelCaseNumber27: u32 = 27,
        aFieldWithALongNameInCamelCaseNumber28: u32 = 28,
        aFieldWithALongNameInCamelCaseNumber29: u32 = 29,
        aFieldWithALongNameInCamelCaseNumber30: u32 = 30,
        aFieldWithALongNameInCamelCaseNumber31: u32 = 31,
        aFieldWithALongNameInCamelCaseNumber32: u32 = 32,
        aFieldWithALongNameInCamelCaseNumber33: u32 = 33,
        aFieldWithALongNameInCamelCaseNumber34: u32 = 34,
        aFieldWithALongNameInCamelCaseNumber35: u32 = 35,
        aFieldWithALongNameInCamelCaseNumber36: u32 = 36,
        aFieldWithALongNameInCamelCaseNumber37: u32 = 37,
        aFieldWithALongNameInCamelCaseNumber38: u32 = 38,
        aFieldWithALongNameInCamelCaseNumber39: u32 = 39,
        aFieldWithALongNameInCamelCaseNumber40: u32 = 40,
        aFieldWithALongNameInCamelCaseNumber41: u32 = 41,
        aFieldWithALongNameInCamelCaseNumber42: u32 = 42,
        aFieldWithALongNameInCamelCaseNumber43: u32 = 43,
        aFieldWithALongNameInCamelCaseNumber44: u32 = 44,
        aFieldWithALongNameInCamelCaseNumber45: u32 = 45,
        aFieldWithALongNameInCamelCaseNumber46: u32 = 46,
        aFieldWithALongNameInCamelCaseNumber47: u32 = 47,
        aFieldWithALongNameInCamelCaseNumber48: u32 = 48,
        aFieldWithALongNameInCamelCaseNumber49: u32 = 49,
        aFieldWithALongNameInCamelCaseNumber50: u32 = 50,
        aFieldWithALongNameInCamelCaseNumber51: u32 = 51,
        aFieldWithALongNameInCamelCaseNumber52: u32 = 52,
        aFieldWithALongNameInCamelCaseNumber53: u32 = 53,
        aFieldWithALongNameInCamelCaseNumber54: u32 = 54,
        aFieldWithALongNameInCamelCaseNumber55: u32 = 55,
        aFieldWithALongNameInCamelCaseNumber56: u32 = 56,
        aFieldWithALongNameInCamelCaseNumber57: u32 = 57,
        aFieldWithALongNameInCamelCaseNumber58: u32 = 58,
        aFieldWithALongNameInCamelCaseNumber59: u32 = 59,
        pub const serde = .{ .rename_all = .snake_case };
    };
    const value: Wide = .{};
    inline for (.{ zerde.bin, zerde.bson, zerde.cbor, zerde.json, zerde.msgpack, zerde.toml, zerde.yaml, zerde.zon }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.serialize(Format, &out.writer, value);
        try std.testing.expectEqual(value, try zerde.parseSlice(Format, Wide, allocator, out.written()));
    }
}
