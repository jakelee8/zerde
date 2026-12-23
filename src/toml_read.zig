//! TOML read-side parser and typed deserializer bridge.
//!
//! TOML is not laid out as a single stream of nested objects the way JSON is,
//! because tables and arrays-of-tables can be declared out of line. This module
//! therefore builds a TOML-specific document index and then exposes the same
//! pull-deserializer protocol that the typed layer already knows how to walk.

const std = @import("std");
const diagnostic_mod = @import("diagnostic.zig");
const Allocator = std.mem.Allocator;
const meta = @import("meta.zig");
const typed = @import("typed.zig");

const document = @import("document.zig");
const StringToken = typed.StringToken;
const Node = document.Node;
const Array = document.Array;
const Table = document.Table;
const Float = document.Float;

pub const ParseError = anyerror;

pub const ReadConfig = struct {
    max_input_bytes: usize = 16 * 1024 * 1024,
    /// The most data items in the whole input, tables and arrays included; keys and values each counted. The read builds a tree of them.
    max_items: usize = std.math.maxInt(usize),
};

pub const TomlDeserializer = document.Deserializer(struct {
    pub const nesting_error = error.TomlNestingTooDeep;
    pub const state_error = error.InvalidTomlState;

    pub fn parse(storage: *document.Storage, input: []const u8, offset: *?usize) !document.Parsed {
        var parser = Parser{ .storage = storage, .input = input };
        defer parser.path.deinit(storage.allocator);
        errdefer offset.* = parser.index;
        return .{ .root = .{ .table = try parser.parseDocument() } };
    }
});

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(effectiveMaxInputBytes(cfg)));
    errdefer allocator.free(input);
    return TomlDeserializer.init(allocator, input, true, effectiveMaxItems(cfg), null);
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return TomlDeserializer.init(allocator, input, false, effectiveMaxItems(cfg), null);
}

/// Like `sliceDeserializer`, but records the failing input offset in `diagnostic` when the document does not parse.
pub fn sliceDeserializerWithDiagnostic(
    allocator: Allocator,
    input: []const u8,
    comptime cfg: anytype,
    diagnostic: *diagnostic_mod.Diagnostic,
) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return TomlDeserializer.init(allocator, input, false, effectiveMaxItems(cfg), diagnostic);
}

pub fn deserialize(comptime T: type, allocator: Allocator, reader: *std.Io.Reader) ParseError!T {
    return deserializeWith(T, allocator, reader, .{}, .{});
}

pub fn deserializeWith(
    comptime T: type,
    allocator: Allocator,
    reader: *std.Io.Reader,
    comptime serde_cfg: anytype,
    comptime read_cfg: anytype,
) ParseError!T {
    var deserializer = try readerDeserializer(allocator, reader, read_cfg);
    defer deserializer.deinit(allocator);
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

pub fn parseSlice(comptime T: type, allocator: Allocator, input: []const u8) ParseError!T {
    return parseSliceWith(T, allocator, input, .{}, .{});
}

pub fn parseSliceWith(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    comptime serde_cfg: anytype,
    comptime read_cfg: anytype,
) ParseError!T {
    var deserializer = try sliceDeserializer(allocator, input, read_cfg);
    defer deserializer.deinit(allocator);
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

pub fn parseSliceAliased(comptime T: type, allocator: Allocator, input: []const u8) ParseError!T {
    return parseSliceAliasedWith(T, allocator, input, .{}, .{});
}

pub fn parseSliceAliasedWith(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    comptime serde_cfg: anytype,
    comptime read_cfg: anytype,
) ParseError!T {
    var deserializer = try sliceDeserializer(allocator, input, read_cfg);
    defer deserializer.deinit(allocator);
    deserializer.can_borrow_strings = true;
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

const Parser = struct {
    storage: *document.Storage,
    input: []const u8,
    index: usize = 0,
    /// The arrays open around the value being read.
    depth: usize = 0,
    /// The keys of the path being read, reused from line to line.
    path: std.ArrayList(StringToken) = .empty,

    const Error = Allocator.Error || error{
        DuplicateField,
        UnexpectedEndOfInput,
        UnexpectedToken,
        UnexpectedType,
        TrailingCharacters,
        InvalidNumber,
        InvalidStringEscape,
        InvalidUnicodeEscape,
        InvalidUnicodeSurrogate,
        InvalidStringCharacter,
        InvalidBareKey,
        InvalidTomlState,
        UnsupportedTomlFeature,
        TomlNestingTooDeep,
        TooManyItems,
    };

    fn parseDocument(self: *Parser) Error!*Table {
        const root = try self.newTable(.explicit);
        var current_table = root;

        while (true) {
            try self.skipTrivia();
            if (self.eof()) break;

            if (self.peek() == '[') {
                current_table = try self.parseHeader(root);
            } else {
                try self.parseKeyValue(current_table);
            }

            try self.finishLine();
        }

        return root;
    }

    fn parseHeader(self: *Parser, root: *Table) Error!*Table {
        if (self.consume() != '[') return error.UnexpectedToken;
        const array_of_tables = self.peek() == '[';
        if (array_of_tables) _ = self.consume();

        self.skipInlineSpace();
        const path = try self.parseKeyPath();
        self.skipInlineSpace();
        if (self.consume() != ']') return error.UnexpectedToken;
        if (array_of_tables and self.consume() != ']') return error.UnexpectedToken;

        // A header may go through any table, and the last table of an array of tables.
        var table = root;
        for (path[0 .. path.len - 1]) |segment| {
            table = if (table.find(segment.bytes)) |entry| switch (entry.value) {
                .table => |child| child,
                .array => |array| try lastTable(array),
                else => return error.UnexpectedType,
            } else try self.addTable(table, segment, .implicit);
        }
        const leaf = path[path.len - 1];
        const entry = table.find(leaf.bytes);
        if (array_of_tables) return self.appendTable(table, leaf, entry);

        const found = entry orelse return self.addTable(table, leaf, .explicit);
        switch (found.value) {
            .table => |child| {
                // A table is named once, and a dotted key names it.
                if (child.state != .implicit) return error.DuplicateField;
                child.state = .explicit;
                return child;
            },
            else => return error.UnexpectedType,
        }
    }

    /// A new table at the end of the array of tables `leaf` of `table`, which `entry` is when it is there.
    fn appendTable(self: *Parser, table: *Table, leaf: StringToken, entry: ?*document.Entry) Error!*Table {
        const array = if (entry) |found| switch (found.value) {
            .array => |array| blk: {
                _ = try lastTable(array);
                break :blk array;
            },
            else => return error.UnexpectedType,
        } else blk: {
            const array = try self.storage.newArray();
            try self.storage.addEntry(table, leaf, .{ .array = array });
            break :blk array;
        };
        const child = try self.newTable(.explicit);
        try self.storage.addItem(array, .{ .table = child });
        return child;
    }

    fn parseKeyValue(self: *Parser, current_table: *Table) Error!void {
        const path = try self.parseKeyPath();
        self.skipInlineSpace();
        if (self.consume() != '=') return error.UnexpectedToken;
        self.skipInlineSpace();

        // A dotted key extends only the tables that dotted keys made. An array of tables is not one.
        var table = current_table;
        for (path[0 .. path.len - 1]) |segment| {
            table = if (table.find(segment.bytes)) |entry| switch (entry.value) {
                .table => |child| if (child.state == .dotted) child else return error.DuplicateField,
                .array => return error.DuplicateField,
                else => return error.UnexpectedType,
            } else try self.addTable(table, segment, .dotted);
        }
        const value = try self.parseValue();
        try self.storage.addEntry(table, path[path.len - 1], value);
    }

    fn newTable(self: *Parser, state: @FieldType(Table, "state")) Error!*Table {
        const table = try self.storage.newTable();
        table.state = state;
        return table;
    }

    fn addTable(self: *Parser, parent: *Table, key: StringToken, state: @FieldType(Table, "state")) Error!*Table {
        const table = try self.newTable(state);
        try self.storage.addEntry(parent, key, .{ .table = table });
        return table;
    }

    fn lastTable(array: *Array) Error!*Table {
        if (array.items.items.len == 0) return error.InvalidTomlState;
        return switch (array.items.items[array.items.items.len - 1]) {
            .table => |table| table,
            else => error.UnexpectedType,
        };
    }

    /// The keys of a dotted path, at least one. They are valid until the next path is read.
    fn parseKeyPath(self: *Parser) Error![]const StringToken {
        self.path.clearRetainingCapacity();
        try self.path.append(self.storage.allocator, try self.parseKeyToken());
        while (true) {
            self.skipInlineSpace();
            if (self.peek() != '.') break;
            _ = self.consume();
            self.skipInlineSpace();
            try self.path.append(self.storage.allocator, try self.parseKeyToken());
        }

        return self.path.items;
    }

    fn parseKeyToken(self: *Parser) Error!StringToken {
        return switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            '"' => try self.parseStringToken(),
            else => try self.parseBareKey(),
        };
    }

    fn parseBareKey(self: *Parser) Error!StringToken {
        const start = self.index;
        while (self.peek()) |c| {
            if (!(std.ascii.isAlphabetic(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) break;
            _ = self.consume();
        }

        if (self.index == start) return error.InvalidBareKey;
        return .{
            .bytes = self.input[start..self.index],
            .allocated = false,
        };
    }

    fn parseValue(self: *Parser) Error!Node {
        return switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            '"' => .{ .string = try self.parseStringToken() },
            '[' => try self.parseArray(),
            't', 'f' => .{ .bool = try self.parseBool() },
            '-', '+', '0'...'9', 'i', 'n' => try self.parseNumber(),
            '{', '\'' => error.UnsupportedTomlFeature,
            else => error.UnexpectedToken,
        };
    }

    fn parseBool(self: *Parser) Error!bool {
        return switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            't' => blk: {
                try self.consumeLiteral("true");
                break :blk true;
            },
            'f' => blk: {
                try self.consumeLiteral("false");
                break :blk false;
            },
            else => error.UnexpectedToken,
        };
    }

    fn parseArray(self: *Parser) Error!Node {
        if (self.consume() != '[') return error.UnexpectedToken;
        if (self.depth == document.max_nesting) return error.TomlNestingTooDeep;
        self.depth += 1;
        defer self.depth -= 1;

        const array = try self.storage.newArray();
        try self.skipTrivia();
        if (self.peek() == ']') {
            _ = self.consume();
            return .{ .array = array };
        }

        while (true) {
            try self.storage.addItem(array, try self.parseValue());

            try self.skipTrivia();
            const next = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (next) {
                ',' => {
                    try self.skipTrivia();
                    if (self.peek() == ']') {
                        _ = self.consume();
                        return .{ .array = array };
                    }
                },
                ']' => return .{ .array = array },
                else => return error.UnexpectedToken,
            }
        }
    }

    /// A TOML 1.0 number: a decimal integer, a `0x`, `0o` or `0b` integer, a float, or `inf` and `nan` with an optional sign.
    /// `_` may stand between two digits, and nowhere else. A decimal integer part has no leading zero (`0123`, `00.5`), a
    /// fraction or an exponent needs a digit (`1.`, `1e`), and a prefixed integer has no sign. The text is never rounded to
    /// decide what a number is: an integer and a float are each parsed from the text (`parseInt` skips the `_` that
    /// `scanDigits` accepted, `parseFloat` takes them).
    fn parseNumber(self: *Parser) Error!Node {
        const start = self.index;
        const negative = self.peek() == '-';
        const signed = negative or self.peek() == '+';
        if (signed) _ = self.consume();

        const first = self.peek() orelse return error.UnexpectedEndOfInput;
        if (first == 'i' or first == 'n') return self.parseSpecialFloat(negative);
        if (first == '0' and self.index + 1 < self.input.len) {
            const radix: ?u8 = switch (self.input[self.index + 1]) {
                'x' => 16,
                'o' => 8,
                'b' => 2,
                else => null,
            };
            if (radix) |base| {
                if (signed) return error.InvalidNumber;
                self.index += 2;
                const digits_start = self.index;
                try self.scanDigits(base);
                return .{ .integer = try parseInteger(self.input[digits_start..self.index], base) };
            }
        }

        var is_float = false;
        switch (first) {
            '0' => _ = self.consume(),
            '1'...'9' => try self.scanDigits(10),
            else => return error.InvalidNumber,
        }

        if (self.peek() == '.') {
            is_float = true;
            _ = self.consume();
            try self.scanDigits(10);
        }

        if (self.peek()) |c| {
            if (c == 'e' or c == 'E') {
                is_float = true;
                _ = self.consume();
                if (self.peek()) |sign| {
                    if (sign == '+' or sign == '-') _ = self.consume();
                }
                try self.scanDigits(10);
            }
        }

        const text = self.input[start..self.index];
        if (is_float) return .{ .float = try parseFloatText(text) };
        return .{ .integer = try parseInteger(text, 10) };
    }

    /// `inf` or `nan`, the sign (if any) consumed by the caller.
    fn parseSpecialFloat(self: *Parser, negative: bool) Error!Node {
        const rest = self.input[self.index..];
        const value: f64 = if (std.mem.startsWith(u8, rest, "inf"))
            if (negative) -std.math.inf(f64) else std.math.inf(f64)
        else if (std.mem.startsWith(u8, rest, "nan"))
            if (negative) -std.math.nan(f64) else std.math.nan(f64)
        else
            return error.UnexpectedToken;
        self.index += 3;
        return .{ .float = .{ .value = value } };
    }

    /// One digit of `base` and then digits, each of them alone or after one `_`: `1_000`, not `1__0`, `_1`, `1_`.
    fn scanDigits(self: *Parser, base: u8) Error!void {
        if (!isDigitOf(self.peek() orelse return error.InvalidNumber, base)) return error.InvalidNumber;
        _ = self.consume();
        while (self.peek()) |c| {
            if (isDigitOf(c, base)) {
                _ = self.consume();
            } else if (c == '_') {
                _ = self.consume();
                if (!isDigitOf(self.peek() orelse return error.InvalidNumber, base)) return error.InvalidNumber;
                _ = self.consume();
            } else break;
        }
    }

    /// A basic string, borrowed from the input unless it has an escape.
    fn parseStringToken(self: *Parser) Error!StringToken {
        if (self.consume() != '"') return error.UnexpectedToken;

        const start = self.index;
        var chunk_start = start;
        var builder: std.ArrayList(u8) = .empty;
        errdefer builder.deinit(self.storage.allocator);
        while (true) {
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (c) {
                '"' => {
                    if (chunk_start == start) return .{ .bytes = self.input[start .. self.index - 1], .allocated = false };
                    try builder.appendSlice(self.storage.allocator, self.input[chunk_start .. self.index - 1]);
                    return .{ .bytes = try self.storage.keep(&builder), .allocated = true };
                },
                '\\' => {
                    try builder.appendSlice(self.storage.allocator, self.input[chunk_start .. self.index - 1]);
                    try self.appendEscape(&builder);
                    chunk_start = self.index;
                },
                '\t' => {},
                0...8, 10...31, 127 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    fn appendEscape(self: *Parser, builder: *std.ArrayList(u8)) Error!void {
        const escape = self.consume() orelse return error.UnexpectedEndOfInput;
        switch (escape) {
            '"', '\\' => try builder.append(self.storage.allocator, escape),
            'b' => try builder.append(self.storage.allocator, '\x08'),
            'f' => try builder.append(self.storage.allocator, '\x0c'),
            'n' => try builder.append(self.storage.allocator, '\n'),
            'r' => try builder.append(self.storage.allocator, '\r'),
            't' => try builder.append(self.storage.allocator, '\t'),
            'u' => try self.appendUnicodeEscape(builder, 4),
            'U' => try self.appendUnicodeEscape(builder, 8),
            else => return error.InvalidStringEscape,
        }
    }

    fn appendUnicodeEscape(self: *Parser, builder: *std.ArrayList(u8), comptime digits: usize) Error!void {
        const codepoint = try self.parseHexCodepoint(digits);
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &utf8) catch return error.InvalidUnicodeEscape;
        try builder.appendSlice(self.storage.allocator, utf8[0..len]);
    }

    fn parseHexCodepoint(self: *Parser, comptime digits: usize) Error!u21 {
        var value: u32 = 0;
        var count: usize = 0;
        while (count < digits) : (count += 1) {
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            value <<= 4;
            value |= switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => 10 + (c - 'a'),
                'A'...'F' => 10 + (c - 'A'),
                else => return error.InvalidUnicodeEscape,
            };
        }

        if (value > std.math.maxInt(u21)) return error.InvalidUnicodeEscape;
        if (value >= 0xD800 and value <= 0xDFFF) return error.InvalidUnicodeSurrogate;
        return @as(u21, @intCast(value));
    }

    fn finishLine(self: *Parser) Error!void {
        self.skipInlineSpace();
        if (self.peek() == '#') try self.skipComment();
        if (self.eof()) return;
        if (self.peek() == '\n' or self.peek() == '\r') return self.consumeLineEnding();
        return error.TrailingCharacters;
    }

    fn skipTrivia(self: *Parser) Error!void {
        while (true) {
            self.skipInlineSpace();
            if (self.peek() == '#') try self.skipComment();

            if (self.peek()) |c| {
                if (c == '\n' or c == '\r') {
                    try self.consumeLineEnding();
                    continue;
                }
            }
            break;
        }
    }

    fn consumeLiteral(self: *Parser, comptime expected: []const u8) Error!void {
        inline for (expected) |c| {
            if (self.consume() != c) return error.UnexpectedToken;
        }
    }

    fn skipInlineSpace(self: *Parser) void {
        while (self.peek()) |c| {
            switch (c) {
                ' ', '\t' => _ = self.consume(),
                else => return,
            }
        }
    }

    /// The comment at `#`, up to the end of its line. A control character other than a tab is not allowed in it.
    fn skipComment(self: *Parser) Error!void {
        while (self.peek()) |c| {
            switch (c) {
                '\n', '\r' => return,
                '\t' => {},
                0...8, 11, 12, 14...31, 127 => return error.InvalidStringCharacter,
                else => {},
            }
            _ = self.consume();
        }
    }

    /// LF or CRLF. A CR alone ends no line.
    fn consumeLineEnding(self: *Parser) Error!void {
        if (self.consume() == '\r' and self.consume() != '\n') return error.UnexpectedToken;
    }

    fn peek(self: *Parser) ?u8 {
        if (self.index >= self.input.len) return null;
        return self.input[self.index];
    }

    fn consume(self: *Parser) ?u8 {
        const c = self.peek() orelse return null;
        self.index += 1;
        return c;
    }

    fn eof(self: *Parser) bool {
        return self.index >= self.input.len;
    }
};

fn effectiveMaxItems(comptime cfg: anytype) usize {
    if (comptime meta.hasField(@TypeOf(cfg), "max_items")) return @field(cfg, "max_items");
    return (ReadConfig{}).max_items;
}

fn effectiveMaxInputBytes(comptime cfg: anytype) usize {
    if (comptime meta.hasField(@TypeOf(cfg), "max_input_bytes")) return @field(cfg, "max_input_bytes");
    return 16 * 1024 * 1024;
}

test "typed deserialize nested struct from toml" {
    const Example = struct {
        serviceName: []const u8,
        port: u16,
        metadata: struct {
            owner: []const u8,
            retries: []const u8,
        },
        weights: []const f32,

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const allocator = std.testing.allocator;
    const decoded = try parseSliceWith(Example, allocator,
        \\service_name = "api"
        \\port = 8080
        \\weights = [0.5, 1.25]
        \\
        \\[metadata]
        \\owner = "platform"
        \\retries = "three"
        \\
    , .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(allocator, decoded);

    try std.testing.expectEqualStrings("api", decoded.serviceName);
    try std.testing.expectEqual(@as(u16, 8080), decoded.port);
    try std.testing.expectEqual(@as(usize, 2), decoded.weights.len);
    try std.testing.expectEqualStrings("platform", decoded.metadata.owner);
    try std.testing.expectEqualStrings("three", decoded.metadata.retries);
}

test "typed deserialize arrays of tables from toml" {
    const Example = struct {
        serviceName: []const u8,
        endpoints: []const struct {
            path: []const u8,
            enabled: bool,
        },

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const allocator = std.testing.allocator;
    const decoded = try parseSliceWith(Example, allocator,
        \\service_name = "api"
        \\
        \\[[endpoints]]
        \\path = "/health"
        \\enabled = true
        \\
        \\[[endpoints]]
        \\path = "/ready"
        \\enabled = false
        \\
    , .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(allocator, decoded);

    try std.testing.expectEqualStrings("api", decoded.serviceName);
    try std.testing.expectEqual(@as(usize, 2), decoded.endpoints.len);
    try std.testing.expectEqualStrings("/health", decoded.endpoints[0].path);
    try std.testing.expectEqual(true, decoded.endpoints[0].enabled);
    try std.testing.expectEqualStrings("/ready", decoded.endpoints[1].path);
    try std.testing.expectEqual(false, decoded.endpoints[1].enabled);
}

test "typed deserialize supports rename defaults and optional fields" {
    const Example = struct {
        firstName: []const u8,
        accountId: u64,
        nickname: ?[]const u8,
    };

    const allocator = std.testing.allocator;
    const decoded = try parseSliceWith(Example, allocator,
        \\first_name = "Ada"
        \\account_id = 99
        \\
    , .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(allocator, decoded);

    try std.testing.expectEqualStrings("Ada", decoded.firstName);
    try std.testing.expectEqual(@as(u64, 99), decoded.accountId);
    try std.testing.expectEqual(@as(?[]const u8, null), decoded.nickname);
}

test "typed deserialize detects duplicate and unknown toml fields" {
    const Example = struct {
        port: u16,
    };

    try std.testing.expectError(
        error.DuplicateField,
        parseSliceWith(Example, std.testing.allocator,
            \\port = 8080
            \\port = 9090
            \\
        , .{}, .{}),
    );

    try std.testing.expectError(
        error.UnknownField,
        parseSliceWith(Example, std.testing.allocator,
            \\port = 8080
            \\extra = 1
            \\
        , .{
            .deny_unknown_fields = true,
        }, .{}),
    );
}

test "parseSliceAliased reuses toml string bytes from input" {
    const Example = struct {
        serviceName: []const u8,
        nickname: []const u8,

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const input =
        \\service_name = "Franky"
        \\nickname = "Cutty Flam"
        \\
    ;

    const decoded = try parseSliceAliased(Example, std.testing.allocator, input);
    try std.testing.expectEqualStrings("Franky", decoded.serviceName);
    try std.testing.expectEqualStrings("Cutty Flam", decoded.nickname);

    const begin = @intFromPtr(input.ptr);
    const end = begin + input.len;
    const service_ptr = @intFromPtr(decoded.serviceName.ptr);
    const nickname_ptr = @intFromPtr(decoded.nickname.ptr);
    try std.testing.expect(service_ptr >= begin and service_ptr < end);
    try std.testing.expect(nickname_ptr >= begin and nickname_ptr < end);
}

test "parseSlice keeps toml strings owned at the typed edge" {
    const Example = struct {
        serviceName: []const u8,

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const input =
        \\service_name = "Franky"
        \\
    ;

    const decoded = try parseSliceWith(Example, std.testing.allocator, input, .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualStrings("Franky", decoded.serviceName);

    const begin = @intFromPtr(input.ptr);
    const end = begin + input.len;
    const service_ptr = @intFromPtr(decoded.serviceName.ptr);
    try std.testing.expect(service_ptr < begin or service_ptr >= end);
}

test "toml reader entrypoint works" {
    const Example = struct {
        serviceName: []const u8,
        port: u16,
    };

    var reader = std.Io.Reader.fixed(
        \\service_name = "api"
        \\port = 8080
        \\
    );

    const allocator = std.testing.allocator;
    const decoded = try deserializeWith(Example, allocator, &reader, .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(allocator, decoded);

    try std.testing.expectEqualStrings("api", decoded.serviceName);
    try std.testing.expectEqual(@as(u16, 8080), decoded.port);
}

fn isDigitOf(c: u8, base: u8) bool {
    _ = std.fmt.charToDigit(c, base) catch return false;
    return true;
}

/// The integer of a text that `scanDigits` accepted, with its sign for a decimal (`parseInt` skips the `_` between
/// digits). A value that does not fit `i128` is not a number this reader holds: `error.InvalidNumber`.
fn parseInteger(text: []const u8, base: u8) error{InvalidNumber}!i128 {
    return std.fmt.parseInt(i128, text, base) catch error.InvalidNumber;
}

/// The float of a decimal text whose `_` stand between digits (`parseFloat` takes those), in place: no copy, so no number is
/// refused for its length.
fn parseFloatText(text: []const u8) error{InvalidNumber}!Float {
    const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
    return .{ .value = value, .text = text };
}
