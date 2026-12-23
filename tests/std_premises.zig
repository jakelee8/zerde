//! What the readers rely on from Zig's standard library, as tests that run against the toolchain in use. A new Zig that
//! changes one of these fails here before it changes a read.

const std = @import("std");
const Ast = std.zig.Ast;

const allocator = std.testing.allocator;

test "std.fmt.parseInt takes no fraction and no exponent, so a float token is never an integer by it" {
    try std.testing.expectEqual(@as(i64, 2), try std.fmt.parseInt(i64, "2", 10));
    for ([_][]const u8{ "2.0", "1e2", "1E2", "-0.0", "1.5e3", "2." }) |text| {
        try std.testing.expectError(error.InvalidCharacter, std.fmt.parseInt(i64, text, 10));
    }
}

fn rootTag(source: [:0]const u8) !Ast.Node.Tag {
    var ast = try Ast.parse(allocator, source, .{ .mode = .zon });
    defer ast.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
    return ast.nodeTag(ast.rootDecls()[0]);
}

test "the values of ZON are these nodes of Zig's syntax tree" {
    inline for (.{
        .{ "inf", .identifier },
        .{ "@\"inf\"", .identifier },
        .{ "-inf", .negation },
        .{ "-1", .negation },
        .{ "1e5000", .number_literal },
        .{ "'a'", .char_literal },
        .{ "\"a\"", .string_literal },
        .{ "\\\\a\n", .multiline_string_literal },
        .{ ".a", .enum_literal },
        .{ ".{}", .struct_init_dot_two },
        .{ ".{ 1, 2 }", .array_init_dot_two },
        .{ ".{ 1, 2, 3 }", .array_init_dot },
        .{ ".{ .a = 1, .b = 2, }", .struct_init_dot_two_comma },
        .{ ".{ .a = 1, .b = 2, .c = 3 }", .struct_init_dot },
    }) |case| try std.testing.expectEqual(@as(Ast.Node.Tag, case[1]), try rootTag(case[0]));
}

test "the name of a struct field is the token two before its value" {
    var ast = try Ast.parse(allocator, ".{ .a = -1, .@\"b c\" = .{ .d = .e } }", .{ .mode = .zon });
    defer ast.deinit(allocator);
    var buffer: [2]Ast.Node.Index = undefined;
    const fields = ast.fullStructInit(&buffer, ast.rootDecls()[0]).?.ast.fields;
    try std.testing.expectEqualStrings("a", ast.tokenSlice(ast.firstToken(fields[0]) - 2));
    try std.testing.expectEqualStrings("@\"b c\"", ast.tokenSlice(ast.firstToken(fields[1]) - 2));
}

test "a ZON number literal is an integer or a float by its text" {
    try std.testing.expectEqual(@as(u64, 16), std.zig.parseNumberLiteral("0x1_0").int);
    try std.testing.expect(std.zig.parseNumberLiteral("99999999999999999999") == .big_int);
    try std.testing.expect(std.zig.parseNumberLiteral("1e5000") == .float);
    try std.testing.expect(std.zig.parseNumberLiteral("0x1p4") == .float);
    try std.testing.expect(std.zig.parseNumberLiteral("01") == .failure);
}
