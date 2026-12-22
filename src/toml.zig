//! TOML backend for the typed walk.
//!
//! TOML cannot emit fields in arbitrary order if nested tables are involved, so
//! this backend asks the typed layer for two struct passes: scalars first, then
//! nested tables and arrays-of-tables.

const std = @import("std");
const Allocator = std.mem.Allocator;
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const read_impl = @import("toml_read.zig");
const json_format = @import("json.zig");
const bulk = @import("bulk.zig");
const document = @import("document.zig");

pub const ReadConfig = read_impl.ReadConfig;
pub const WriteConfig = struct {};

pub const readerDeserializer = read_impl.readerDeserializer;
pub const sliceDeserializer = read_impl.sliceDeserializer;
pub const sliceDeserializerWithDiagnostic = read_impl.sliceDeserializerWithDiagnostic;
pub const deserialize = read_impl.deserialize;
pub const deserializeWith = read_impl.deserializeWith;
pub const parseSlice = read_impl.parseSlice;
pub const parseSliceWith = read_impl.parseSliceWith;
pub const parseSliceAliased = read_impl.parseSliceAliased;
pub const parseSliceAliasedWith = read_impl.parseSliceAliasedWith;

/// Streaming TOML writer used by the typed layer.
pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) TomlSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return TomlSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn TomlSerializer(comptime Config: type) type {
    return struct {
        writer: *std.Io.Writer,
        cfg: Config,
        /// The tables and arrays open, at most what the reader takes.
        depth: usize = 0,
        table_path: [document.max_nesting][]const u8 = undefined,
        table_path_len: usize = 0,
        array_table_field_stack: [document.max_nesting][]const u8 = undefined,
        array_table_field_len: usize = 0,
        inline_array_first: [document.max_nesting]bool = undefined,
        inline_array_len: usize = 0,
        current_field: ?[]const u8 = null,
        wrote_anything: bool = false,
        root_started: bool = false,

        const Self = @This();

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn emitNull(self: *Self) !void {
            _ = self;
            return error.TomlNullUnsupported;
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.ensureValueContext();
            try writeBool(self.writer, value);
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            try self.ensureValueContext();
            try writeInteger(self.writer, value);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            try self.ensureValueContext();
            try writeFloat(self.writer, value);
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            try self.ensureValueContext();
            try writeBasicString(self.writer, value);
        }

        pub fn emitEnum(self: *Self, comptime Enum: type, value: Enum) !void {
            try self.ensureValueContext();
            try writeBasicString(self.writer, @tagName(value));
        }

        pub fn serializeSequence(self: *Self, comptime Sequence: type, value: Sequence, comptime cfg: anytype) !bool {
            _ = cfg;
            if (!isInlineSequenceType(Sequence)) return false;

            try self.ensureValueContext();
            try self.writeInlineValue(Sequence, value);
            return true;
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = T;
            _ = self.cfg;
            try self.enter();
            if (!self.root_started and self.current_field == null and self.table_path_len == 0) {
                self.root_started = true;
            }
        }

        pub fn structPassCount(comptime T: type) usize {
            _ = T;
            return 2;
        }

        // Pass 0 writes plain key/value fields, pass 1 writes nested tables.
        pub fn includeStructField(comptime Parent: type, comptime FieldType: type, comptime pass: usize) bool {
            if (comptime holdsStructLists(FieldType)) @compileError("TOML has no form here for a list of lists of structs: " ++ @typeName(Parent));
            return switch (pass) {
                0 => !isStructType(FieldType) and !isArrayOfStructs(FieldType),
                1 => isStructType(FieldType) or isArrayOfStructs(FieldType),
                else => false,
            };
        }

        pub fn beginStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !bool {
            _ = Parent;
            self.current_field = name;

            if (isStructType(FieldType)) {
                // Nested structs become TOML tables.
                try self.writeTableHeader(name, false);
                self.pushTable(name);
                return true;
            }

            if (isArrayOfStructs(FieldType)) {
                // Arrays of structs are emitted one element at a time as array-of-table entries.
                self.pushArrayTableField(name);
                return true;
            }

            try writeKey(self.writer, name);
            try self.writer.writeAll(" = ");
            return true;
        }

        pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {
            _ = Parent;
            _ = name;

            if (isStructType(FieldType)) {
                self.popTable();
                self.current_field = null;
                self.wrote_anything = true;
                return;
            }

            if (isArrayOfStructs(FieldType)) {
                self.popArrayTableField();
                self.current_field = null;
                self.wrote_anything = true;
                return;
            }

            try self.writer.writeByte('\n');
            self.current_field = null;
            self.wrote_anything = true;
        }

        pub fn endStruct(self: *Self, comptime T: type) !void {
            _ = T;
            self.depth -= 1;
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            try self.enter();
            if (isStructType(Child)) {
                if (len == 0) return error.EmptyTomlArrayOfTables;
                return;
            }

            // Non-struct arrays stay inline in TOML.
            try self.ensureValueContext();
            try self.writer.writeByte('[');
            self.pushInlineArray();
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = index;
            if (isStructType(Child)) {
                const field_name = if (self.array_table_field_len != 0)
                    self.array_table_field_stack[self.array_table_field_len - 1]
                else
                    self.current_field orelse return error.InvalidTomlState;
                try self.writeTableHeader(field_name, true);
                self.pushTable(field_name);
                return;
            }

            const first = &self.inline_array_first[self.inline_array_len - 1];
            if (!first.*) {
                try self.writer.writeAll(", ");
            } else {
                first.* = false;
            }
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = index;
            if (isStructType(Child)) {
                self.popTable();
                self.wrote_anything = true;
            }
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = len;
            self.depth -= 1;
            if (isStructType(Child)) return;

            self.inline_array_len -= 1;
            try self.writer.writeByte(']');
        }

        /// Refuses a container that the reader would refuse (`document.max_nesting`). The stacks below are that large.
        fn enter(self: *Self) !void {
            if (self.depth == document.max_nesting) return error.TomlNestingTooDeep;
            self.depth += 1;
        }

        fn ensureValueContext(self: *Self) !void {
            if (self.current_field == null and self.inline_array_len == 0) {
                return error.TomlInvalidTopLevelType;
            }
        }

        fn writeTableHeader(self: *Self, field_name: []const u8, array_of_tables: bool) !void {
            if (self.wrote_anything) try self.writer.writeByte('\n');

            if (array_of_tables) {
                try self.writer.writeAll("[[");
            } else {
                try self.writer.writeByte('[');
            }

            try self.writeQualifiedKey(field_name);

            if (array_of_tables) {
                try self.writer.writeAll("]]\n");
            } else {
                try self.writer.writeAll("]\n");
            }
        }

        fn writeQualifiedKey(self: *Self, field_name: []const u8) !void {
            for (0..self.table_path_len) |index| {
                if (index != 0) try self.writer.writeByte('.');
                try writeKey(self.writer, self.table_path[index]);
            }
            if (self.table_path_len != 0) try self.writer.writeByte('.');
            try writeKey(self.writer, field_name);
        }

        fn writeInlineValue(self: *Self, comptime T: type, value: T) !void {
            switch (@typeInfo(T)) {
                .bool => try writeBool(self.writer, value),
                .int, .comptime_int => try writeInteger(self.writer, value),
                .float, .comptime_float => try writeFloat(self.writer, value),
                .@"enum" => try writeInlineEnum(self.writer, T, value),
                .@"struct" => if (T == typed.ByteString)
                    try writeBasicString(self.writer, value.bytes)
                else if (comptime meta.isPacked(T))
                    try writeInteger(self.writer, meta.packedToInt(T, value))
                else
                    return error.UnsupportedType,
                .optional => {
                    if (value) |child| {
                        try self.writeInlineValue(@TypeOf(child), child);
                    } else {
                        return error.TomlNullUnsupported;
                    }
                },
                .array => |info| {
                    if (info.child == u8) {
                        try writeBasicString(self.writer, value[0..]);
                        return;
                    }
                    try self.writeInlineSequenceContents(T, value);
                },
                .pointer => |info| switch (info.size) {
                    .slice => {
                        if (info.child == u8) {
                            try writeBasicString(self.writer, value);
                            return;
                        }
                        try self.writeInlineSequenceContents(T, value);
                    },
                    .one => try self.writeInlineValue(info.child, value.*),
                    else => return error.UnsupportedType,
                },
                else => return error.UnsupportedType,
            }
        }

        fn writeInlineSequenceContents(self: *Self, comptime T: type, value: T) !void {
            const Child = sequenceChild(T);

            try self.enter();
            defer self.depth -= 1;
            try self.writer.writeByte('[');
            var first = true;

            switch (@typeInfo(Child)) {
                .bool => for (value) |item| {
                    try writeInlineSeparator(self.writer, &first);
                    try writeBool(self.writer, item);
                },
                .int, .comptime_int => for (value) |item| {
                    try writeInlineSeparator(self.writer, &first);
                    try writeInteger(self.writer, item);
                },
                .float, .comptime_float => for (value) |item| {
                    try writeInlineSeparator(self.writer, &first);
                    try writeFloat(self.writer, item);
                },
                .@"enum" => for (value) |item| {
                    try writeInlineSeparator(self.writer, &first);
                    try writeInlineEnum(self.writer, Child, item);
                },
                .array => |info| {
                    if (info.child == u8) {
                        for (value) |item| {
                            try writeInlineSeparator(self.writer, &first);
                            try writeBasicString(self.writer, item[0..]);
                        }
                    } else {
                        for (value) |item| {
                            try writeInlineSeparator(self.writer, &first);
                            try self.writeInlineValue(Child, item);
                        }
                    }
                },
                .pointer => |info| {
                    if (info.size == .slice and info.child == u8) {
                        for (value) |item| {
                            try writeInlineSeparator(self.writer, &first);
                            try writeBasicString(self.writer, item);
                        }
                    } else {
                        for (value) |item| {
                            try writeInlineSeparator(self.writer, &first);
                            try self.writeInlineValue(Child, item);
                        }
                    }
                },
                else => for (value) |item| {
                    try writeInlineSeparator(self.writer, &first);
                    try self.writeInlineValue(Child, item);
                },
            }
            try self.writer.writeByte(']');
        }

        fn pushTable(self: *Self, field_name: []const u8) void {
            self.table_path[self.table_path_len] = field_name;
            self.table_path_len += 1;
        }

        fn popTable(self: *Self) void {
            self.table_path_len -= 1;
        }

        fn pushInlineArray(self: *Self) void {
            self.inline_array_first[self.inline_array_len] = true;
            self.inline_array_len += 1;
        }

        fn pushArrayTableField(self: *Self, field_name: []const u8) void {
            self.array_table_field_stack[self.array_table_field_len] = field_name;
            self.array_table_field_len += 1;
        }

        fn popArrayTableField(self: *Self) void {
            self.array_table_field_len -= 1;
        }
    };
}

pub fn serialize(writer: *std.Io.Writer, value: anytype) !void {
    try serializeWith(writer, value, .{}, .{});
}

/// Convenience wrapper around the format-neutral typed serializer.
pub fn serializeWith(
    writer: *std.Io.Writer,
    value: anytype,
    comptime serde_cfg: anytype,
    comptime format_cfg: anytype,
) !void {
    try typed.serialize(@This(), writer, value, serde_cfg, format_cfg);
}

/// Whether a value of `T` is written as a table. A `ByteString` is text.
fn isStructType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| T != typed.ByteString and !info.is_tuple and info.layout != .@"packed",
        .pointer => |info| info.size == .one and isStructType(info.child),
        .optional => |info| isStructType(info.child),
        else => false,
    };
}

fn isArrayOfStructs(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |info| isStructType(info.child),
        .pointer => |info| switch (info.size) {
            .slice => isStructType(info.child),
            .one => isArrayOfStructs(info.child),
            else => false,
        },
        .optional => |info| isArrayOfStructs(info.child),
        else => false,
    };
}

/// Whether `T` is a list that holds lists of structs, at any depth: TOML writes a list of structs as an array of tables, which
/// cannot stand inside another list without inline tables.
fn holdsStructLists(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |info| isArrayOfStructs(info.child) or holdsStructLists(info.child),
        .pointer => |info| switch (info.size) {
            .slice => isArrayOfStructs(info.child) or holdsStructLists(info.child),
            .one => holdsStructLists(info.child),
            else => false,
        },
        .optional => |info| holdsStructLists(info.child),
        else => false,
    };
}

fn isInlineSequenceType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |info| info.child != u8 and !isStructType(info.child) and !isArrayOfStructs(info.child),
        .pointer => |info| switch (info.size) {
            .slice => info.child != u8 and !isStructType(info.child) and !isArrayOfStructs(info.child),
            else => false,
        },
        else => false,
    };
}

fn sequenceChild(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .array => |info| info.child,
        .pointer => |info| switch (info.size) {
            .slice => info.child,
            .one => sequenceChild(info.child),
            else => @compileError("unsupported sequence type: " ++ @typeName(T)),
        },
        else => @compileError("unsupported sequence type: " ++ @typeName(T)),
    };
}

fn isBareKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (!(std.ascii.isAlphabetic(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) {
            return false;
        }
    }
    return true;
}

/// Writes a key: bare when TOML allows it, else a basic string.
pub fn writeKey(writer: *std.Io.Writer, key: []const u8) !void {
    if (isBareKey(key)) {
        try writer.writeAll(key);
    } else {
        try writeBasicString(writer, key);
    }
}

/// Writes `bytes` as a basic string. A TOML document is UTF-8, so bytes that are not are `error.InvalidUtf8`.
pub fn writeBasicString(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (!bulk.validUtf8(bytes)) return error.InvalidUtf8;
    try writer.writeByte('"');
    var cursor: usize = 0;
    while (cursor <= bytes.len) {
        const escape_index = std.mem.indexOfAnyPos(u8, bytes, cursor, &toml_escape_bytes) orelse bytes.len;
        if (cursor != escape_index) {
            try writer.writeAll(bytes[cursor..escape_index]);
        }
        if (escape_index == bytes.len) break;
        try writeEscapedTomlByte(writer, bytes[escape_index]);
        cursor = escape_index + 1;
    }
    try writer.writeByte('"');
}

fn writeBool(writer: *std.Io.Writer, value: bool) !void {
    if (value) {
        try writer.writeAll("true");
    } else {
        try writer.writeAll("false");
    }
}

/// An integer that the reader holds: one outside the range of `i128` is refused.
fn writeInteger(writer: *std.Io.Writer, value: anytype) !void {
    try writer.print("{d}", .{std.math.cast(i128, value) orelse return error.IntegerOverflow});
}

/// A float as a TOML float, which always has a point or an exponent (`2.0`, `1e+39`: not `2`, an integer, nor the digits of
/// `1e39`, which no reader takes); `inf`, `-inf` and `nan` are TOML's own words.
pub fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    if (std.math.isNan(value)) {
        try writer.writeAll("nan");
        return;
    }
    if (std.math.isInf(value)) {
        try writer.writeAll(if (value < 0) "-inf" else "inf");
        return;
    }
    var buffer: [json_format.float_text_pointed_max]u8 = undefined;
    try writer.writeAll(json_format.floatTextPointed(&buffer, value));
}

const toml_escape_bytes = [_]u8{
    '"',  '\\',
    '\n', '\r',
    '\t', 0x08,
    0x0c, 0x00,
    0x01, 0x02,
    0x03, 0x04,
    0x05, 0x06,
    0x07, 0x0b,
    0x0e, 0x0f,
    0x10, 0x11,
    0x12, 0x13,
    0x14, 0x15,
    0x16, 0x17,
    0x18, 0x19,
    0x1a, 0x1b,
    0x1c, 0x1d,
    0x1e, 0x1f,
    0x7f,
};

fn writeEscapedTomlByte(writer: *std.Io.Writer, byte: u8) !void {
    switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0x08 => try writer.writeAll("\\b"),
        0x0c => try writer.writeAll("\\f"),
        0x00...0x07, 0x0b, 0x0e...0x1f, 0x7f => {
            const hex = "0123456789abcdef";
            try writer.writeAll("\\u00");
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        },
        else => unreachable,
    }
}

/// An enum value inside an inline array: its name, or its number when it has none.
fn writeInlineEnum(writer: *std.Io.Writer, comptime Enum: type, value: Enum) !void {
    if (typed.isUnnamed(Enum, value)) return writeInteger(writer, @backingInt(value));
    try writeBasicString(writer, @tagName(value));
}

fn writeInlineSeparator(writer: *std.Io.Writer, first: *bool) !void {
    if (!first.*) {
        try writer.writeAll(", ");
    } else {
        first.* = false;
    }
}

test "serialize nested struct to toml" {
    const Config = struct {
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

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serializeWith(&out.writer, Config{
        .serviceName = "api",
        .port = 8080,
        .metadata = .{
            .owner = "platform",
            .retries = "three",
        },
        .weights = &.{ 0.5, 1.25 },
    }, .{
        .rename_all = .snake_case,
    }, .{});

    try std.testing.expectEqualStrings(
        \\service_name = "api"
        \\port = 8080
        \\weights = [0.5, 1.25]
        \\
        \\[metadata]
        \\owner = "platform"
        \\retries = "three"
        \\
    , out.written());
}

test "serialize TOML string escapes control bytes" {
    const Example = struct {
        value: []const u8,
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serialize(&out.writer, Example{
        .value = "a\x08b\x0cc\x01",
    });

    try std.testing.expectEqualStrings(
        \\value = "a\bb\fc\u0001"
        \\
    , out.written());
}

test "serialize nested inline arrays to toml" {
    const Example = struct {
        values: [2][3]u16,
        labels: [2][2][]const u8,
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serialize(&out.writer, Example{
        .values = .{
            .{ 1, 2, 3 },
            .{ 4, 5, 6 },
        },
        .labels = .{
            .{ "a", "b" },
            .{ "c", "d" },
        },
    });

    try std.testing.expectEqualStrings(
        \\values = [[1, 2, 3], [4, 5, 6]]
        \\labels = [["a", "b"], ["c", "d"]]
        \\
    , out.written());
}
