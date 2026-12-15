//! What the readers rely on from Zig's standard library, as tests that run against the toolchain in use. A new Zig that
//! changes one of these fails here before it changes a read.

const std = @import("std");
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;
const ZonGen = std.zig.ZonGen;

const allocator = std.testing.allocator;

test "std.fmt.parseInt takes no fraction and no exponent, so a float token is never an integer by it" {
    try std.testing.expectEqual(@as(i64, 2), try std.fmt.parseInt(i64, "2", 10));
    for ([_][]const u8{ "2.0", "1e2", "1E2", "-0.0", "1.5e3", "2." }) |text| {
        try std.testing.expectError(error.InvalidCharacter, std.fmt.parseInt(i64, text, 10));
    }
}

fn zoirOf(source: [:0]const u8) !struct { ast: Ast, zoir: Zoir } {
    var ast = try Ast.parse(allocator, source, .{ .mode = .zon });
    errdefer ast.deinit(allocator);
    const zoir = try ZonGen.generate(allocator, ast, .{ .parse_str_lits = false });
    return .{ .ast = ast, .zoir = zoir };
}

test "a ZON infinity or NaN is an identifier node, never a float literal" {
    inline for (.{
        .{ "inf", .pos_inf },
        .{ "-inf", .neg_inf },
        .{ "nan", .nan },
    }) |case| {
        var parsed = try zoirOf(case[0]);
        defer parsed.ast.deinit(allocator);
        defer parsed.zoir.deinit(allocator);
        const node = Zoir.Node.Index.root.get(&parsed.zoir);
        try std.testing.expectEqual(@as(std.meta.Tag(Zoir.Node), case[1]), std.meta.activeTag(node));
    }
}

test "a ZON float literal beyond the range of f128 is a float literal that holds infinity" {
    var parsed = try zoirOf("1e5000");
    defer parsed.ast.deinit(allocator);
    defer parsed.zoir.deinit(allocator);
    const node = Zoir.Node.Index.root.get(&parsed.zoir);
    try std.testing.expect(node == .float_literal);
    try std.testing.expect(std.math.isInf(node.float_literal));
}
