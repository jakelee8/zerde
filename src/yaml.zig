//! YAML backend for the typed walk.
//!
//! The serializer writes a practical block-YAML subset directly from the typed
//! walk. The read path lives in `yaml_read.zig` and feeds the same typed
//! deserializer protocol used by the other backends.

const std = @import("std");
const Format = @This();
const Allocator = std.mem.Allocator;
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const read_impl = @import("yaml_read.zig");
const json_format = @import("json.zig");
const bulk = @import("bulk.zig");
const document = @import("document.zig");
const float_text = @import("float_text.zig");
const root = @import("root.zig");
const diagnostic_mod = @import("diagnostic.zig");

pub const ReadConfig = read_impl.ReadConfig;
pub const WriteConfig = struct {
    indent_width: usize = 2,
};

pub const readerDeserializer = read_impl.readerDeserializer;
pub const sliceDeserializer = read_impl.sliceDeserializer;
pub const sliceDeserializerWithDiagnostic = read_impl.sliceDeserializerWithDiagnostic;
pub const deserialize = read_impl.deserialize;
pub const deserializeWith = read_impl.deserializeWith;
pub const parseSlice = read_impl.parseSlice;
pub const parseSliceWith = read_impl.parseSliceWith;
pub const parseSliceAliased = read_impl.parseSliceAliased;
pub const parseSliceAliasedWith = read_impl.parseSliceAliasedWith;

const ObjectFrame = struct {
    /// The column of the keys.
    indent: usize,
    /// What stands before the first key: nothing for the root, `key:` for a field's value, or the `-` of the sequence item at
    /// this column.
    opening: union(enum) { root, field, item: usize },
    first_field_written: bool = false,
};

const ArrayFrame = struct {
    /// The column of the items.
    indent: usize,
    /// Whether `key:` or `-` stands before the first item, which then starts a line.
    newline_first: bool,
};

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) YamlSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return YamlSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn YamlSerializer(comptime Config: type) type {
    return struct {
        writer: *std.Io.Writer,
        cfg: Config,
        /// The mappings and sequences open, at most what the reader takes.
        depth: usize = 0,
        object_stack: [document.max_nesting]ObjectFrame = undefined,
        object_len: usize = 0,
        array_stack: [document.max_nesting]ArrayFrame = undefined,
        array_len: usize = 0,
        /// What the next value follows: nothing, the `key:` just written, or the sequence item at this column. A scalar goes
        /// on the same line, and a block of a mapping or sequence on the lines below.
        pending: union(enum) { none, field, item: usize } = .none,

        const Self = @This();

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn emitNull(self: *Self) !void {
            try self.prepareValuePrefix();
            try self.writer.writeAll("null");
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.prepareValuePrefix();
            try self.writer.writeAll(if (value) "true" else "false");
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            try self.prepareValuePrefix();
            try writeInteger(self.writer, value);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            try self.prepareValuePrefix();
            try writeFloat(self.writer, value);
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            try self.prepareValuePrefix();
            try writeScalarString(self.writer, value);
        }

        pub fn emitEnum(self: *Self, comptime _: type, value: anytype) !void {
            try self.prepareValuePrefix();
            try writeScalarString(self.writer, @tagName(value));
        }

        pub fn serializeSequence(self: *Self, comptime Sequence: type, value: Sequence, comptime cfg: anytype) !bool {
            // An empty sequence has no items to put on separate lines, so it is always written inline.
            if (!isInlineSequenceType(Sequence) and !isEmptySequence(Sequence, value)) return false;

            try self.prepareValuePrefix();
            var inner: InlineSerializer = .{ .writer = self.writer, .depth = self.depth };
            if (comptime isInlineSequenceType(Sequence)) {
                try typed.serializeWithin(&inner, value, cfg, Format, .{});
            } else {
                const Child = std.meta.Elem(Sequence);
                try inner.beginArray(Child, 0);
                try inner.endArray(Child, 0);
            }
            return true;
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = T;
            const frame: ObjectFrame = switch (self.pending) {
                .none => .{ .indent = 0, .opening = .root },
                .field => .{ .indent = self.currentObjectFrame().indent + effectiveIndentWidth(self.cfg), .opening = .field },
                .item => |indent| .{ .indent = indent + effectiveIndentWidth(self.cfg), .opening = .{ .item = indent } },
            };
            self.pending = .none;
            try self.pushObject(frame);
        }

        pub fn structPassCount(comptime T: type) usize {
            _ = T;
            return 1;
        }

        pub fn includeStructField(comptime Parent: type, comptime FieldType: type, comptime pass: usize) bool {
            _ = Parent;
            _ = FieldType;
            _ = pass;
            return true;
        }

        pub fn beginStructFieldValue(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type, value: FieldType) !bool {
            _ = Parent;
            _ = value;

            const frame = self.currentObjectFrame();
            if (!frame.first_field_written and frame.opening == .item) {
                try self.writeItemMarker(frame.opening.item);
            } else {
                if (frame.first_field_written or frame.opening == .field) try self.writer.writeByte('\n');
                try self.writeIndent(frame.indent);
            }
            frame.first_field_written = true;

            if (comptime isPlainName(name)) {
                try self.writer.writeAll(name ++ ":");
            } else {
                try writeKey(self.writer, name);
                try self.writer.writeByte(':');
            }
            self.pending = .field;

            return true;
        }

        pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {
            _ = self;
            _ = Parent;
            _ = name;
            _ = FieldType;
        }

        pub fn endStruct(self: *Self, comptime T: type) !void {
            _ = T;
            const frame = self.popObject();
            if (frame.first_field_written) return;
            // A mapping without entries is `{}`, and at the root it is the empty document.
            switch (frame.opening) {
                .root => return,
                .field => try self.writer.writeByte(' '),
                .item => |indent| try self.writeItemMarker(indent),
            }
            try self.writer.writeAll("{}");
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            const frame: ArrayFrame = switch (self.pending) {
                .none => .{ .indent = 0, .newline_first = false },
                .field => .{ .indent = self.currentObjectFrame().indent + effectiveIndentWidth(self.cfg), .newline_first = true },
                .item => |indent| blk: {
                    try self.writeIndent(indent);
                    try self.writer.writeByte('-');
                    break :blk .{ .indent = indent + effectiveIndentWidth(self.cfg), .newline_first = true };
                },
            };
            self.pending = .none;
            try self.pushArray(frame);
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = Child;
            const frame = self.currentArrayFrame();
            if (index != 0 or frame.newline_first) try self.writer.writeByte('\n');
            self.pending = .{ .item = frame.indent };
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            _ = self.popArray();
        }

        fn prepareValuePrefix(self: *Self) !void {
            switch (self.pending) {
                .none => return,
                .field => try self.writer.writeByte(' '),
                .item => |indent| try self.writeItemMarker(indent),
            }
            self.pending = .none;
        }

        /// The `-` of a sequence item at column `indent`, padded to the column of a mapping that starts on its line.
        fn writeItemMarker(self: *Self, indent: usize) !void {
            try self.writeIndent(indent);
            try self.writer.writeByte('-');
            try self.writeIndent(effectiveIndentWidth(self.cfg) - 1);
        }

        fn writeIndent(self: *Self, indent: usize) !void {
            var remaining = indent;
            while (remaining != 0) {
                const chunk = @min(remaining, spaces.len);
                try self.writer.writeAll(spaces[0..chunk]);
                remaining -= chunk;
            }
        }

        fn pushObject(self: *Self, frame: ObjectFrame) !void {
            self.depth = try document.deeper(self.depth, error.YamlNestingTooDeep);
            self.object_stack[self.object_len] = frame;
            self.object_len += 1;
        }

        fn popObject(self: *Self) ObjectFrame {
            self.object_len -= 1;
            self.depth -= 1;
            return self.object_stack[self.object_len];
        }

        fn currentObjectFrame(self: *Self) *ObjectFrame {
            return &self.object_stack[self.object_len - 1];
        }

        fn pushArray(self: *Self, frame: ArrayFrame) !void {
            self.depth = try document.deeper(self.depth, error.YamlNestingTooDeep);
            self.array_stack[self.array_len] = frame;
            self.array_len += 1;
        }

        fn popArray(self: *Self) ArrayFrame {
            self.array_len -= 1;
            self.depth -= 1;
            return self.array_stack[self.array_len];
        }

        fn currentArrayFrame(self: *Self) *ArrayFrame {
            return &self.array_stack[self.array_len - 1];
        }
    };
}

/// Writes a sequence of scalars, or of such sequences, on one line: `[ a, b ]`.
const InlineSerializer = struct {
    writer: *std.Io.Writer,
    depth: usize,

    const Self = @This();

    pub fn emitNull(self: *Self) !void {
        try self.writer.writeAll("null");
    }

    pub fn emitBool(self: *Self, value: bool) !void {
        try self.writer.writeAll(if (value) "true" else "false");
    }

    pub fn emitInteger(self: *Self, value: anytype) !void {
        try writeInteger(self.writer, value);
    }

    pub fn emitFloat(self: *Self, value: anytype) !void {
        try writeFloat(self.writer, value);
    }

    pub fn emitString(self: *Self, value: []const u8) !void {
        try writeScalarString(self.writer, value);
    }

    pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
        _ = Child;
        self.depth = try document.deeper(self.depth, error.YamlNestingTooDeep);
        try self.writer.writeAll(if (len == 0) "[" else "[ ");
    }

    pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
        _ = Child;
        if (index != 0) try self.writer.writeAll(", ");
    }

    pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
        _ = self;
        _ = Child;
        _ = index;
    }

    pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
        _ = Child;
        self.depth -= 1;
        try self.writer.writeAll(if (len == 0) "]" else " ]");
    }
};

fn writeScalarString(writer: *std.Io.Writer, value: []const u8) !void {
    if (isPlainScalarString(value)) {
        try writer.writeAll(value);
    } else {
        try writeQuotedString(writer, value);
    }
}

const spaces = "                                ";

/// The columns of one level. A mapping that starts on the line of a sequence item needs two for `- `.
fn effectiveIndentWidth(comptime cfg: anytype) usize {
    return @max(2, if (@hasField(@TypeOf(cfg), "indent_width")) @field(cfg, "indent_width") else 2);
}

fn isEmptySequence(comptime T: type, value: T) bool {
    return switch (@typeInfo(T)) {
        .array => |info| info.child != u8 and value.len == 0,
        .pointer => |info| info.size == .slice and info.child != u8 and value.len == 0,
        else => false,
    };
}

fn isInlineSequenceType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |info| info.child != u8 and isInlineSequenceElementType(info.child),
        .pointer => |info| switch (info.size) {
            .slice => info.child != u8 and isInlineSequenceElementType(info.child),
            else => false,
        },
        else => false,
    };
}

fn isInlineSequenceElementType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum" => true,
        .@"struct" => meta.isPacked(T),
        .optional => |info| isInlineSequenceElementType(info.child),
        .array, .pointer => isInlineSequenceType(T),
        else => false,
    };
}

/// An integer that the reader holds: one outside the range of `i128` is refused.
fn writeInteger(writer: *std.Io.Writer, value: anytype) !void {
    // Checked, not converted: the text of a 128-bit integer takes several times as long to make.
    _ = std.math.cast(i128, value) orelse return error.IntegerOverflow;
    try writer.print("{d}", .{value});
}

/// A float as a YAML 1.2 float, which always has a point or an exponent (`2.0`, `1e+39`: not `2`, an integer, nor the digits
/// of `1e39`, which the reader takes for a string); `.inf`, `-.inf` and `.nan` are the core schema's own words.
pub fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    if (std.math.isNan(value)) {
        try writer.writeAll(".nan");
        return;
    }
    if (std.math.isInf(value)) {
        try writer.writeAll(if (value < 0) "-.inf" else ".inf");
        return;
    }
    var buffer: [json_format.float_text_pointed_max]u8 = undefined;
    try writer.writeAll(json_format.floatTextPointed(&buffer, value));
}

/// Writes a mapping key: plain when it is a word that reads as a string, else double-quoted.
pub fn writeKey(writer: *std.Io.Writer, key: []const u8) !void {
    if (isPlainKey(key)) {
        try writer.writeAll(key);
    } else {
        try writeQuotedString(writer, key);
    }
}

/// Writes `value` as a double-quoted scalar. A YAML stream is Unicode, so bytes that are not UTF-8 are `error.InvalidUtf8`.
pub fn writeQuotedString(writer: *std.Io.Writer, value: []const u8) !void {
    if (!bulk.validUtf8(value)) return error.InvalidUtf8;
    try writer.writeByte('"');
    var start: usize = 0;
    var index: usize = 0;
    while (index < value.len) {
        const escape = escapeAt(value, index) orelse {
            index += 1;
            continue;
        };
        try writer.writeAll(value[start..index]);
        switch (escape.codepoint) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...31, 127 => try writer.print("\\x{x:0>2}", .{escape.codepoint}),
            else => try writer.print("\\u{x:0>4}", .{escape.codepoint}),
        }
        index += escape.len;
        start = index;
    }
    try writer.writeAll(value[start..]);
    try writer.writeByte('"');
}

/// A character that a scalar holds only as an escape: its code point, and the bytes of it.
const Escape = struct {
    codepoint: u21,
    len: usize = 1,
};

/// What of the UTF-8 text `value` at `index` is escaped: the quote and the backslash, the control characters (C1 included),
/// and the line and paragraph separators and the byte order mark, which a YAML parser may take as more than text.
fn escapeAt(value: []const u8, index: usize) ?Escape {
    const rest = value[index..];
    return switch (rest[0]) {
        '"', '\\', 0...31, 127 => .{ .codepoint = rest[0] },
        0xc2 => if (rest.len > 1 and rest[1] >= 0x80 and rest[1] <= 0x9f) .{ .codepoint = rest[1], .len = 2 } else null,
        0xe2 => if (std.mem.startsWith(u8, rest, "\u{2028}"))
            .{ .codepoint = 0x2028, .len = 3 }
        else if (std.mem.startsWith(u8, rest, "\u{2029}"))
            .{ .codepoint = 0x2029, .len = 3 }
        else
            null,
        0xef => if (std.mem.startsWith(u8, rest, "\u{feff}")) .{ .codepoint = 0xfeff, .len = 3 } else null,
        else => null,
    };
}

/// A key is plain when it is a word of ASCII letters, digits, `_` and `-` that no parser takes for another type.
fn isPlainKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |char| {
        if (!(std.ascii.isAlphanumeric(char) or char == '_' or char == '-')) return false;
    }
    return readsAsString(key);
}

/// `isPlainKey` of a name that the type states.
fn isPlainName(comptime name: []const u8) bool {
    @setEvalBranchQuota(10_000 + 1_000 * name.len);
    return isPlainKey(name);
}

/// Whether every parser takes the plain scalar `text`, which is not empty, for a string.
fn readsAsString(text: []const u8) bool {
    // The reader's own rule: null, a bool, an integer and a float, `.inf` and `.nan` included, are no strings. Neither is a bool
    // word, which a YAML 1.1 parser takes for a bool.
    if (read_impl.classifyScalar(text) != .string) return false;
    return switch (text[0]) {
        '0'...'9', '+', '-', '.' => !isYaml11Number(text) and !isYaml11Date(text),
        else => true,
    };
}

/// Whether a YAML 1.1 parser may take `text`, which starts with a digit, a sign or a point, for a number. Such a parser drops each
/// `_`, also one that is not between two digits: `1_`, `1_.5`, `0x_`. A number in base 60 holds a `:`, which no plain scalar does.
fn isYaml11Number(text: []const u8) bool {
    const number = if (text[0] == '+' or text[0] == '-') text[1..] else text;
    if (number.len > 2 and number[0] == '0') switch (number[1]) {
        'x' => return isDigits(number[2..], 16),
        'o' => return isDigits(number[2..], 8),
        'b' => return isDigits(number[2..], 2),
        else => {},
    };
    var digits = false;
    var point = false;
    for (number, 0..) |char, index| switch (char) {
        '0'...'9' => digits = true,
        '_' => {},
        '.' => if (point) return false else {
            point = true;
        },
        'e', 'E' => {
            const exponent = number[index + 1 ..];
            const signed = exponent.len > 0 and (exponent[0] == '+' or exponent[0] == '-');
            return digits and isDigits(exponent[@intFromBool(signed)..], 10);
        },
        else => return false,
    };
    return digits;
}

/// Whether `text` holds digits of `base` and `_` only, and at least one of them.
fn isDigits(text: []const u8, base: u8) bool {
    if (text.len == 0) return false;
    for (text) |char| {
        if (char != '_') _ = std.fmt.charToDigit(char, base) catch return false;
    }
    return true;
}

/// Whether `text` is a date of YAML 1.1: `2001-01-01`, or `2001-1-1`. One with a time holds a `:`, which no plain scalar does.
fn isYaml11Date(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '-');
    if (parts.first().len != 4) return false;
    var count: usize = 1;
    while (parts.next()) |part| : (count += 1) {
        if (part.len != 1 and part.len != 2) return false;
    }
    if (count != 3) return false;
    for (text) |char| if (char != '-' and !std.ascii.isDigit(char)) return false;
    return true;
}

fn isPlainScalarString(value: []const u8) bool {
    // Bytes that are not UTF-8 go to `writeQuotedString`, which refuses them.
    if (value.len == 0 or !bulk.validUtf8(value)) return false;
    if (!readsAsString(value)) return false;

    // Zig's numbers start with a digit, a sign or a point, and its float words, `inf`, `infinity` and `nan`, with one of two letters.
    switch (value[0]) {
        '0'...'9', '+', '-', '.', 'i', 'I', 'n', 'N' => if (float_text.parse(f64, value)) |_| return false else |_| {},
        else => {},
    }

    // An indicator, a space, or `...`, which ends a document.
    switch (value[0]) {
        ' ', '-', '?', ':', '#', '[', ']', '\'', '"', '!', '&', '*', '|', '>', '%', '@', '=', '`' => return false,
        else => {},
    }
    if (std.mem.startsWith(u8, value, "...") and (value.len == 3 or value[3] == ' ')) return false;
    if (value[value.len - 1] == ' ') return false;
    // The merge key of YAML 1.1.
    if (std.mem.eql(u8, value, "<<")) return false;

    for (value, 0..) |char, index| {
        switch (char) {
            'a'...'z', 'A'...'Z', '0'...'9', ' ', '-', '_', '.', '/' => {},
            ',', '[', ']', '{', '}', '#', ':' => return false,
            else => if (escapeAt(value, index) != null) return false,
        }
    }

    return true;
}

test "serialize and parse struct to yaml" {
    const Member = struct {
        fullName: []const u8,
        admin: bool,

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const Example = struct {
        firstName: []const u8,
        active: bool,
        samples: [3]u16,
        metadata: struct {
            accountId: u64,
        },
        members: []const Member,

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const expected = Example{
        .firstName = "Ada",
        .active = true,
        .samples = .{ 3, 5, 8 },
        .metadata = .{
            .accountId = 42,
        },
        .members = &.{
            .{ .fullName = "Grace Hopper", .admin = false },
            .{ .fullName = "Edsger Dijkstra", .admin = true },
        },
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serializeWith(&out.writer, expected, .{
        .rename_all = .snake_case,
    }, .{});

    try std.testing.expectEqualStrings(
        \\first_name: Ada
        \\active: true
        \\samples: [ 3, 5, 8 ]
        \\metadata:
        \\  account_id: 42
        \\members:
        \\  - full_name: Grace Hopper
        \\    admin: false
        \\  - full_name: Edsger Dijkstra
        \\    admin: true
    , out.written());

    const decoded = try parseSliceWith(Example, std.testing.allocator, out.written(), .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualDeep(expected, decoded);
}

test "parseSliceAliased reuses yaml string bytes from input" {
    const Example = struct {
        message: []const u8,
    };

    const input =
        \\message: ok
    ;

    const decoded = try parseSliceAliased(Example, std.testing.allocator, input);
    try std.testing.expectEqualStrings("ok", decoded.message);

    const begin = @intFromPtr(input.ptr);
    const end = begin + input.len;
    const ptr = @intFromPtr(decoded.message.ptr);
    try std.testing.expect(ptr >= begin and ptr < end);
}

test "parse quoted yaml string with document markers" {
    const Example = struct {
        name: []const u8,
        port: u16,
    };

    const input =
        \\---
        \\name: "Ada Lovelace"
        \\port: 8080
        \\...
    ;

    const decoded = try parseSlice(Example, std.testing.allocator, input);
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualStrings("Ada Lovelace", decoded.name);
    try std.testing.expectEqual(@as(u16, 8080), decoded.port);
}

pub fn serialize(writer: *std.Io.Writer, value: anytype) !void {
    try serializeWith(writer, value, .{}, .{});
}

pub fn serializeWith(
    writer: *std.Io.Writer,
    value: anytype,
    comptime serde_cfg: anytype,
    comptime format_cfg: anytype,
) !void {
    try typed.serialize(@This(), writer, value, serde_cfg, format_cfg);
}

test "parseSliceWithDiagnostics reports the offset of a tab in yaml indentation" {
    const Doc = struct { a: u8, b: u8 };
    var diagnostic: diagnostic_mod.Diagnostic = .{};
    try std.testing.expectError(error.InvalidYamlIndentation, root.parseSliceWithDiagnostics(
        @This(),
        Doc,
        std.testing.allocator,
        "a: 1\n\tb: 2",
        &diagnostic,
        .{},
        .{},
    ));
    try std.testing.expectEqual(@as(?usize, 5), diagnostic.location.offset);
}
