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
const number_text = @import("number_text.zig");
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
            try bulk.writeBool(self.writer, value);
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

        pub fn serializeWhole(self: *Self, comptime T: type, value: T, comptime cfg: anytype) !bool {
            // A union is a mapping or its payload, as the walk writes it.
            if (comptime @typeInfo(T) == .@"union") return false;
            // An empty sequence has no items to put on separate lines, so it is always written inline.
            if (!isInlineSequenceType(T) and !isEmptySequence(T, value)) return false;

            try self.prepareValuePrefix();
            var inner: InlineSerializer = .{ .writer = self.writer, .depth = self.depth };
            if (comptime isInlineSequenceType(T)) {
                try typed.serializeWithin(&inner, value, cfg, Format, .{});
            } else {
                try inner.beginArray(void, 0);
                try inner.endArray(void, 0);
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

        pub fn beginStructFieldValue(self: *Self, comptime _: type, comptime name: []const u8, comptime FieldType: type, value: FieldType) !bool {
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
                try bulk.writeConstant(self.writer, name ++ ":");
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
            // A mapping without entries is `{}`, at the root too: an empty document reads as null.
            switch (frame.opening) {
                .root => {},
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
        try bulk.writeBool(self.writer, value);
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
        if (index != 0) try bulk.writeConstant(self.writer, ", ");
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
pub fn effectiveIndentWidth(comptime cfg: anytype) usize {
    return @max(2, if (@hasField(@TypeOf(cfg), "indent_width")) @field(cfg, "indent_width") else 2);
}

fn isEmptySequence(comptime T: type, value: T) bool {
    return switch (@typeInfo(T)) {
        .array => |info| info.child != u8 and value.len == 0,
        .pointer => |info| info.size == .slice and info.child != u8 and value.len == 0,
        // A struct by position without fields; the walk asks this of no other struct.
        .@"struct" => |info| info.field_names.len == 0,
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
    try number_text.writeDecimal(writer, value);
}

/// A float as a YAML 1.2 float, which always has a point or an exponent (`2.0`, `1e+39`: not `2`, an integer, nor the digits
/// of `1e39`, which the reader takes for a string); `.inf`, `-.inf` and `.nan` are the core schema's own words.
pub fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    const held = if (@TypeOf(value) == comptime_float) typed.comptimeF64(value) else value;
    if (std.math.isNan(held)) {
        try writer.writeAll(".nan");
        return;
    }
    if (std.math.isInf(held)) {
        try writer.writeAll(if (held < 0) "-.inf" else ".inf");
        return;
    }
    try json_format.writeFloatPointed(writer, held);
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
    // The first stop, which most text does not have, is found with nothing kept for a next one.
    var index = bulk.findStop(.yaml, value, 0);
    var finder: bulk.Finder(.yaml) = .{};
    while (index < value.len) : (index = finder.next(value, index)) {
        // A byte that starts a sequence the scalar holds as it is, or a character that it escapes.
        const escape = escapeAt(value, index) orelse {
            index += 1;
            continue;
        };
        try bulk.writeRun(writer, value[start..index]);
        // The escapes that follow one another, with no scan between them.
        var next: ?Escape = escape;
        while (next) |found| : (next = if (index < value.len) escapeAt(value, index) else null) {
            try writeEscape(writer, found.codepoint);
            index += found.len;
        }
        start = index;
    }
    try writer.writeAll(value[start..]);
    try writer.writeByte('"');
}

fn writeEscape(writer: *std.Io.Writer, codepoint: u21) !void {
    switch (codepoint) {
        '\\' => try bulk.writeConstant(writer, "\\\\"),
        '"' => try bulk.writeConstant(writer, "\\\""),
        '\n' => try bulk.writeConstant(writer, "\\n"),
        '\r' => try bulk.writeConstant(writer, "\\r"),
        '\t' => try bulk.writeConstant(writer, "\\t"),
        0...8, 11, 12, 14...31, 127 => try writer.print("\\x{x:0>2}", .{codepoint}),
        else => try writer.print("\\u{x:0>4}", .{codepoint}),
    }
}

/// A character that a scalar holds only as an escape: its code point, and the bytes of it.
const Escape = struct {
    codepoint: u21,
    len: usize = 1,
};

/// What of the UTF-8 text `value` at `index` is escaped: the quote and the backslash, the control characters (C1 included),
/// the line and paragraph separators and the byte order mark, which a YAML parser may take as more than text, and U+FFFE and
/// U+FFFF. Other parsers refuse some of these raw, which this reader takes.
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
        0xef => if (std.mem.startsWith(u8, rest, "\u{feff}"))
            .{ .codepoint = 0xfeff, .len = 3 }
        else if (std.mem.startsWith(u8, rest, "\u{fffe}"))
            .{ .codepoint = 0xfffe, .len = 3 }
        else if (std.mem.startsWith(u8, rest, "\u{ffff}"))
            .{ .codepoint = 0xffff, .len = 3 }
        else
            null,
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

/// Whether every parser takes the plain scalar `text`, which is not empty, for a string. A text that starts as a number or a date does
/// counts as none: the parsers differ in what they take then (`1_`, `0b+1`, `2001-01-01`), and no number or date starts in another way.
fn readsAsString(text: []const u8) bool {
    return switch (text[0]) {
        '0'...'9', '+', '-', '.' => false,
        // The words: null and the bools by the reader's own rule, with the bool words, which a YAML 1.1 parser takes for a bool.
        else => read_impl.classifyScalar(text) == .string,
    };
}

fn isPlainScalarString(value: []const u8) bool {
    // Bytes that are not UTF-8 go to `writeQuotedString`, which refuses them.
    if (value.len == 0 or !bulk.validUtf8(value)) return false;
    if (!readsAsString(value)) return false;

    // Zig's float words, `inf`, `infinity` and `nan`, start with one of two letters.
    switch (value[0]) {
        'i', 'I', 'n', 'N' => if (float_text.parse(f64, value)) |_| return false else |_| {},
        else => {},
    }

    // An indicator or a space.
    switch (value[0]) {
        ' ', '?', ':', '#', '[', ']', '\'', '"', '!', '&', '*', '|', '>', '%', '@', '=', '`' => return false,
        else => {},
    }
    if (value[value.len - 1] == ' ') return false;
    // The merge key of YAML 1.1.
    if (std.mem.eql(u8, value, "<<")) return false;

    var index = bulk.findStop(.yaml_plain, value, 0);
    var finder: bulk.Finder(.yaml_plain) = .{};
    while (index < value.len) : (index = finder.next(value, index + 1)) {
        switch (value[index]) {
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
