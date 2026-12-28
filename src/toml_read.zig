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
const timestamp = @import("timestamp.zig");
const Array = document.Array;
const Table = document.Table;

pub const ParseError = anyerror;

pub const ReadConfig = struct {
    /// The read builds a tree of the items it counts.
    limits: meta.Limits = .{},
};

pub const TomlDeserializer = document.Deserializer(struct {
    pub const nesting_error = error.TomlNestingTooDeep;
    pub const state_error = error.InvalidTomlState;
    pub const native_format: ?typed.NativeFormat = .toml;
    pub const root_is_table = true;
    pub const has_no_null = true;

    pub fn parse(storage: *document.Storage, input: []const u8, offset: *?usize) !document.Parsed {
        var parser = Parser{ .storage = storage, .input = input };
        errdefer offset.* = parser.index;
        return .{ .root = .{ .table = try parser.parseDocument() } };
    }
});

/// How long the date, time or date-time at the start of `text` is, by the grammar of TOML 1.1, and whether it has an offset. A
/// date that does not exist, a number out of its range and a part that is missing are `error.InvalidTimestamp`. A second of 60
/// is in the grammar: a leap second is refused where the time is read as an instant.
fn scanDateTime(text: []const u8) error{InvalidTimestamp}!struct { len: usize, offset: bool } {
    var at: usize = 0;
    var dated = false;
    if (text.len > 4 and text[4] == '-') {
        const year = @as(u32, try twoAt(text, 0, 99)) * 100 + try twoAt(text, 2, 99);
        const month = try twoAt(text, 5, 12);
        if (month == 0) return error.InvalidTimestamp;
        if (text.len < 8 or text[7] != '-') return error.InvalidTimestamp;
        const day = try twoAt(text, 8, 31);
        if (day == 0 or day > timestamp.daysInMonth(year, month)) return error.InvalidTimestamp;
        at = 10;
        dated = true;
        // A time follows after `T`, or after a space that a time stands behind.
        const after = text[at..];
        if (after.len > 0 and (after[0] == 'T' or after[0] == 't')) {
            at += 1;
        } else if (after.len > 3 and after[0] == ' ' and std.ascii.isDigit(after[1]) and std.ascii.isDigit(after[2]) and after[3] == ':') {
            at += 1;
        } else return .{ .len = at, .offset = false };
    }
    _ = try twoAt(text, at, 23);
    if (text.len <= at + 2 or text[at + 2] != ':') return error.InvalidTimestamp;
    _ = try twoAt(text, at + 3, 59);
    at += 5;
    if (at < text.len and text[at] == ':') {
        _ = try twoAt(text, at + 1, 60);
        at += 3;
        if (at < text.len and text[at] == '.') {
            at += 1;
            const start = at;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
            if (at == start) return error.InvalidTimestamp;
        }
    }
    if (!dated or at == text.len) return .{ .len = at, .offset = false };
    switch (text[at]) {
        'Z', 'z' => return .{ .len = at + 1, .offset = true },
        '+', '-' => {
            _ = try twoAt(text, at + 1, 23);
            if (text.len <= at + 3 or text[at + 3] != ':') return error.InvalidTimestamp;
            _ = try twoAt(text, at + 4, 59);
            return .{ .len = at + 6, .offset = true };
        },
        else => return .{ .len = at, .offset = false },
    }
}

/// The two digits of `text` at `at`, at most `max`.
fn twoAt(text: []const u8, at: usize, max: u8) error{InvalidTimestamp}!u8 {
    if (text.len < at + 2) return error.InvalidTimestamp;
    return timestamp.two(text[at..][0..2], max);
}

/// Whether the whole of `text` is one local date-time, date or time.
pub fn isLocal(text: []const u8) bool {
    const found = scanDateTime(text) catch return false;
    return found.len == text.len and !found.offset;
}

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    errdefer allocator.free(input);
    return TomlDeserializer.init(allocator, input, true, cfg, null);
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return TomlDeserializer.init(allocator, input, false, cfg, null);
}

/// Like `sliceDeserializer`, but records the failing input offset in `diagnostic` when the document does not parse.
pub fn sliceDeserializerWithDiagnostic(
    allocator: Allocator,
    input: []const u8,
    comptime cfg: anytype,
    diagnostic: *diagnostic_mod.Diagnostic,
) !TomlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return TomlDeserializer.init(allocator, input, false, cfg, diagnostic);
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
        InvalidTimestamp,
        InvalidTomlState,
        TomlNestingTooDeep,
        TooManyItems,
        StringTooLong,
    };

    fn parseDocument(self: *Parser) Error!*Table {
        const root = try self.newTable(.explicit);
        var current_table = root;
        if (std.mem.startsWith(u8, self.input, "\u{feff}")) self.index = "\u{feff}".len;

        while (true) {
            try self.skipTrivia();
            if (self.eof()) break;

            if (self.take('[')) {
                current_table = try self.parseHeader(root);
            } else {
                try self.parseKeyValue(current_table, 0);
            }

            try self.finishLine();
        }

        return root;
    }

    /// The table that a header names, after its first bracket.
    fn parseHeader(self: *Parser, root: *Table) Error!*Table {
        const array_of_tables = self.take('[');
        self.skipInlineSpace();
        const place = try self.parseKeyPath(root, .header);
        if (!self.take(']') or (array_of_tables and !self.take(']'))) return error.UnexpectedToken;

        const entry = place.table.find(place.key.bytes);
        if (array_of_tables) return self.appendTable(place, entry);

        const found = entry orelse return self.addTable(place, .explicit);
        switch (found.value) {
            .table => |child| {
                child.state = try child.state.named();
                return child;
            },
            else => return error.UnexpectedType,
        }
    }

    /// A new table at the end of the array of tables at `place`, which `entry` is when it is there.
    fn appendTable(self: *Parser, place: Place, entry: ?*document.Entry) Error!*Table {
        const array = if (entry) |found| switch (found.value) {
            .array => |array| blk: {
                // An array of inline tables is whole.
                _ = try (try lastTable(array)).state.passed();
                break :blk array;
            },
            else => return error.UnexpectedType,
        } else blk: {
            const array = try self.storage.newArray();
            try self.storage.addEntry(place.table, place.key, .{ .array = array });
            break :blk array;
        };
        const child = try self.newTable(.explicit);
        try self.storage.addItem(array, .{ .table = child });
        return child;
    }

    /// Reads `key = value` into `table`, with `depth` arrays and inline tables open around it.
    fn parseKeyValue(self: *Parser, table: *Table, depth: usize) Error!void {
        const place = try self.parseKeyPath(table, .dotted);
        if (!self.take('=')) return error.UnexpectedToken;
        self.skipInlineSpace();
        try self.storage.addEntry(place.table, place.key, try self.parseValue(depth));
    }

    /// Where a dotted path leads: the table that its last key is a member of.
    const Place = struct { table: *Table, key: StringToken };

    /// Reads a dotted path and the space after it, and goes from `table` through a table for each key but the last.
    fn parseKeyPath(self: *Parser, start: *Table, comptime by: enum { header, dotted }) Error!Place {
        var table = start;
        while (true) {
            const place: Place = .{ .table = table, .key = try self.parseKeyToken() };
            self.skipInlineSpace();
            if (!self.take('.')) return place;
            self.skipInlineSpace();

            const entry = table.find(place.key.bytes) orelse {
                table = try self.addTable(place, if (by == .header) .implicit else .dotted);
                continue;
            };
            table = switch (entry.value) {
                .table => |child| child,
                // The last table of an array of tables stands for it.
                .array => |array| try lastTable(array),
                else => return error.UnexpectedType,
            };
            table.state = try if (by == .header) table.state.passed() else table.state.extended();
        }
    }

    fn newTable(self: *Parser, state: document.State) Error!*Table {
        const table = try self.storage.newTable();
        table.state = state;
        return table;
    }

    fn addTable(self: *Parser, place: Place, state: document.State) Error!*Table {
        const table = try self.newTable(state);
        try self.storage.addEntry(place.table, place.key, .{ .table = table });
        return table;
    }

    fn lastTable(array: *Array) Error!*Table {
        if (array.items.items.len == 0) return error.DuplicateField;
        return switch (array.items.items[array.items.items.len - 1]) {
            .table => |table| table,
            else => error.UnexpectedType,
        };
    }

    fn parseKeyToken(self: *Parser) Error!StringToken {
        return switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            '"' => try self.parseString('"', false),
            '\'' => try self.parseString('\'', false),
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

    /// The value here, with `depth` arrays and inline tables open around it.
    fn parseValue(self: *Parser, depth: usize) Error!Node {
        return switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            inline '"', '\'' => |quote| .{ .string = if (self.opensMultiline(quote)) try self.parseString(quote, true) else try self.parseString(quote, false) },
            '[' => .{ .array = try self.parseArray(depth) },
            '{' => .{ .table = try self.parseInlineTable(depth) },
            't', 'f' => .{ .bool = try self.parseBool() },
            '-', '+', '0'...'9', 'i', 'n' => try self.parseNumber(),
            else => error.UnexpectedToken,
        };
    }

    /// Whether the run of digits at `start` ends as the year of a date (`1979-`) or the hour of a time (`07:`) does, which
    /// no number goes on with.
    fn opensDateTime(self: *const Parser, start: usize) bool {
        var at = start;
        while (at < self.input.len and std.ascii.isDigit(self.input[at])) at += 1;
        if (at == self.input.len) return false;
        return switch (self.input[at]) {
            '-' => at - start == 4,
            ':' => at - start == 2,
            else => false,
        };
    }

    /// The date, time or date-time at `start`.
    noinline fn parseDateTime(self: *Parser, start: usize) Error!Node {
        const found = try scanDateTime(self.input[start..]);
        self.index = start + found.len;
        return .{ .datetime = .{ .text = self.input[start..self.index], .offset = found.offset } };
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

    fn parseArray(self: *Parser, depth: usize) Error!*Array {
        const array = try self.storage.newArray();
        const inner = try self.open(depth);
        while (!self.take(']')) {
            const item = try self.parseValue(inner);
            // Out of line: with the limit checks in this loop, the compiler makes a read of short arrays take more cycles.
            try @call(.never_inline, document.Storage.admitItem, .{ self.storage, item });
            try self.endItem(']');
            // `endItem` stops at the next item or at the `]`. An array stays open under another one only at an item that is a
            // container, so with room taken ahead of other items alone, a nest that breaks off holds the room of one in each.
            const more = switch (self.peek() orelse ']') {
                ']', '[', '{' => false,
                else => true,
            };
            try self.storage.appendItem(array, item, more);
        }
        return array;
    }

    fn parseInlineTable(self: *Parser, depth: usize) Error!*Table {
        const table = try self.newTable(.inlined);
        const inner = try self.open(depth);
        while (!self.take('}')) {
            try self.parseKeyValue(table, inner);
            try self.endItem('}');
        }
        return table;
    }

    /// Takes the bracket that opens an array or an inline table and what stands before its first item. Returns the depth inside it.
    fn open(self: *Parser, depth: usize) Error!usize {
        if (depth >= self.storage.max_depth) return error.TomlNestingTooDeep;
        self.index += 1;
        try self.skipTrivia();
        return depth + 1;
    }

    /// Takes what stands after an item: a comma and what stands before the next item, unless `close` follows.
    fn endItem(self: *Parser, close: u8) Error!void {
        try self.skipTrivia();
        if (self.take(',')) return self.skipTrivia();
        if (self.eof()) return error.UnexpectedEndOfInput;
        if (self.peek() != close) return error.UnexpectedToken;
    }

    /// A number: a decimal integer, a `0x`, `0o` or `0b` integer, a float, or `inf` and `nan` with an optional sign.
    /// `_` may stand between two digits, and nowhere else. A decimal integer part has no leading zero (`0123`, `00.5`), a
    /// fraction or an exponent needs a digit (`1.`, `1e`), and a prefixed integer has no sign. The text is never rounded to
    /// decide what a number is: an integer is parsed from the text (`parseInt` skips the `_` that `scanDigits` accepted),
    /// and a float is its text, which the read converts.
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
            // A date or a time starts as a number does, and the byte that ends its first digits tells it from one
            // (`opensDateTime`, which a sign does not pass). Behind a leading zero a digit goes on in a date or a time alone.
            '0' => {
                _ = self.consume();
                if (self.peek()) |c| if (std.ascii.isDigit(c) and self.opensDateTime(start)) return self.parseDateTime(start);
            },
            '1'...'9' => try self.scanDigits(10),
            else => return error.InvalidNumber,
        }

        // One switch on the byte that ends the first digits: a fraction, an exponent, or the rest of a date or a time.
        if (self.peek()) |next| switch (next) {
            '.' => {
                is_float = true;
                _ = self.consume();
                try self.scanDigits(10);
                if (self.peek()) |c| if (c == 'e' or c == 'E') try self.scanExponent();
            },
            'e', 'E' => {
                is_float = true;
                try self.scanExponent();
            },
            '-', ':' => if (self.opensDateTime(start)) return self.parseDateTime(start),
            else => {},
        };

        const text = self.input[start..self.index];
        if (is_float) return .{ .float = text };
        return .{ .integer = try parseInteger(text, 10) };
    }

    /// The exponent of a float, whose `e` is next.
    fn scanExponent(self: *Parser) Error!void {
        _ = self.consume();
        if (self.peek()) |sign| {
            if (sign == '+' or sign == '-') _ = self.consume();
        }
        try self.scanDigits(10);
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
        return .{ .float_word = value };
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

    /// Whether the string at `quote` opens with three quotes.
    fn opensMultiline(self: *Parser, comptime quote: u8) bool {
        const rest = self.input[self.index + 1 ..];
        return rest.len >= 2 and rest[0] == quote and rest[1] == quote;
    }

    /// The string at `quote`: a basic string (`"`) or a literal one (`'`), in one line or `multiline`. It is borrowed from the input
    /// unless it has an escape.
    fn parseString(self: *Parser, comptime quote: u8, comptime multiline: bool) Error!StringToken {
        self.index += if (multiline) 3 else 1;
        if (multiline) self.skipFirstNewline();

        const start = self.index;
        var chunk_start = start;
        var builder: std.ArrayList(u8) = .empty;
        errdefer builder.deinit(self.storage.allocator);
        while (true) {
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (c) {
                quote => {
                    const end = if (multiline) self.closeMultiline(quote) orelse continue else self.index - 1;
                    if (chunk_start == start) return .{ .bytes = self.input[start..end], .allocated = false };
                    try builder.appendSlice(self.storage.allocator, self.input[chunk_start..end]);
                    return .{ .bytes = try self.storage.keep(&builder), .allocated = true };
                },
                '\\' => if (quote == '"') {
                    try builder.appendSlice(self.storage.allocator, self.input[chunk_start .. self.index - 1]);
                    if (!multiline or !try self.skipLineEnd()) try self.appendEscape(&builder);
                    chunk_start = self.index;
                },
                '\n' => if (!multiline) return error.InvalidStringCharacter,
                '\r' => if (!multiline or self.peek() != '\n') return error.InvalidStringCharacter,
                0...8, 11, 12, 14...31, 127 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    /// The newline right after the opening quotes is not part of the string.
    fn skipFirstNewline(self: *Parser) void {
        const rest = self.input[self.index..];
        if (std.mem.startsWith(u8, rest, "\n")) self.index += 1;
        if (std.mem.startsWith(u8, rest, "\r\n")) self.index += 2;
    }

    /// Takes the quotes after the one just taken. The end of the string's content when they close it, else null. The last three of up
    /// to five quotes close it, and those before them belong to it.
    fn closeMultiline(self: *Parser, comptime quote: u8) ?usize {
        const first = self.index - 1;
        while (self.peek() == quote and self.index < first + 5) self.index += 1;
        return if (self.index - first < 3) null else self.index - 3;
    }

    /// After a backslash: when only spaces stand between it and the end of the line, takes everything up to the next character that is no
    /// space and no newline.
    fn skipLineEnd(self: *Parser) Error!bool {
        const start = self.index;
        self.skipInlineSpace();
        if (self.peek() != '\n' and self.peek() != '\r') {
            self.index = start;
            return false;
        }
        while (self.peek() == '\n' or self.peek() == '\r') {
            self.consumeLineEnding() catch return error.InvalidStringCharacter;
            self.skipInlineSpace();
        }
        return true;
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
            'e' => try builder.append(self.storage.allocator, '\x1b'),
            'x' => try self.appendUnicodeEscape(builder, 2),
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

    /// Takes `c` when it is next.
    fn take(self: *Parser, c: u8) bool {
        if (self.peek() != c) return false;
        self.index += 1;
        return true;
    }

    fn eof(self: *Parser) bool {
        return self.index >= self.input.len;
    }
};

test "a toml array takes the room of one item, or at once the room of several" {
    // With `resize_fail_index` 0 a list that grows is moved, and what it held is freed.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var several = try sliceDeserializer(failing.allocator(), "a = [1, 2]\n", .{});
    defer several.deinit(failing.allocator());
    try std.testing.expectEqual(0, failing.deallocations);

    var one = try sliceDeserializer(std.testing.allocator, "a = [1]\nb = [1, # the last\n]\n", .{});
    defer one.deinit(std.testing.allocator);
    for (one.root.table.entries.items) |entry| try std.testing.expectEqual(1, entry.value.array.items.capacity);
}

test "a toml nest that breaks off holds the room of one item in each array" {
    inline for (.{ "[1, ", "[1, {b = " }) |level| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const text = comptime nest: {
            var text: []const u8 = "a = ";
            for (0..40) |_| text = text ++ level;
            break :nest text;
        };
        try std.testing.expectError(error.UnexpectedEndOfInput, sliceDeserializer(failing.allocator(), text, .{}));
        // A list, its one item and, for an inline table, the table and its member.
        const each = @sizeOf(Array) + @sizeOf(Node) + if (level.len > 4) @sizeOf(Table) + @sizeOf(document.Entry) else 0;
        try std.testing.expect(failing.allocated_bytes < 40 * each + 4 * each);
    }
    // At the end of the input no item follows the comma, so the array takes what it takes where `]` does.
    var whole: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var closed = try sliceDeserializer(whole.allocator(), "a = [1, ]", .{});
    defer closed.deinit(whole.allocator());
    var cut: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.expectError(error.UnexpectedEndOfInput, sliceDeserializer(cut.allocator(), "a = [1, ", .{}));
    // The whole document holds one thing more, the member `a`.
    try std.testing.expectEqual(whole.allocated_bytes, cut.allocated_bytes + @sizeOf(document.Entry));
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
