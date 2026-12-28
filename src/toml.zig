//! TOML backend for the typed walk.
//!
//! TOML cannot emit fields in arbitrary order if nested tables are involved, so
//! this backend asks the typed layer for two struct passes: scalars first, then
//! nested tables and arrays-of-tables. What stands within a list is written by a serializer of its own, `InlineSerializer`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Format = @This();
const typed = @import("typed.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const meta = @import("meta.zig");
const read_impl = @import("toml_read.zig");
const json_format = @import("json.zig");
const bulk = @import("bulk.zig");
const document = @import("document.zig");

pub const ReadConfig = read_impl.ReadConfig;
pub const WriteConfig = struct {};

/// The text of a local date-time, date or time, which names no instant.
pub const Local = struct {
    text: []const u8,

    pub const zerde_native: typed.NativeFormat = .toml;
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

/// Streaming TOML writer used by the typed layer.
pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) TomlSerializer {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return .{ .writer = writer };
}

pub const TomlSerializer = struct {
    writer: *std.Io.Writer,
    /// The tables and arrays open, at most what the reader takes.
    depth: usize = 0,
    table_path: [document.max_nesting][]const u8 = undefined,
    table_path_len: usize = 0,
    array_table_field_stack: [document.max_nesting][]const u8 = undefined,
    array_table_field_len: usize = 0,
    current_field: ?[]const u8 = null,
    wrote_anything: bool = false,

    const Self = @This();

    pub const native_format: typed.NativeFormat = .toml;
    pub const root_is_table = true;

    pub fn emitNull(self: *Self) !void {
        _ = self;
        return error.TomlNullUnsupported;
    }

    pub fn emitTimestamp(self: *Self, value: Timestamp) !void {
        try self.ensureValueContext();
        try writeTimestamp(self.writer, value);
    }

    /// A `Local`, the one item of TOML's own.
    pub fn emitNative(self: *Self, value: Local) !void {
        try self.ensureValueContext();
        try writeLocal(self.writer, value.text);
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

    /// A list is written inline, except bytes, which are text, and a list of tables, which is an array of tables. A struct by
    /// position is a list here. A union is written inline too, since whether it is a table depends on its value; at the root it
    /// is the document itself, which the walk writes as a table of one member.
    pub fn serializeWhole(self: *Self, comptime T: type, value: T, comptime cfg: anytype) !bool {
        switch (@typeInfo(T)) {
            .@"union" => if (self.current_field == null) return false,
            .@"struct" => {},
            else => if (comptime std.meta.Elem(T) == u8 or isArrayOfStructs(T)) return false,
        }

        try self.ensureValueContext();
        var inner: InlineSerializer = .{ .writer = self.writer, .depth = self.depth };
        try typed.serializeWithin(&inner, value, cfg, Format, .{});
        return true;
    }

    pub fn beginStruct(self: *Self, comptime T: type) !void {
        _ = T;
        self.depth = try document.deeper(self.depth, error.TomlNestingTooDeep);
    }

    pub fn structPassCount(comptime T: type) usize {
        _ = T;
        return 2;
    }

    // Pass 0 writes plain key/value fields, pass 1 writes nested tables.
    pub fn includeStructField(comptime Parent: type, comptime FieldType: type, comptime pass: usize) bool {
        _ = Parent;
        return switch (pass) {
            0 => !isStructType(FieldType) and !isArrayOfStructs(FieldType),
            1 => isStructType(FieldType) or isArrayOfStructs(FieldType),
            else => false,
        };
    }

    pub fn beginStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !bool {
        comptime assertMember(Parent, name, FieldType);
        if (comptime isEmptyListOfTables(FieldType)) {
            @compileError("an empty array of tables has no form in TOML, and `" ++ name ++ "` is always one: " ++ @typeName(Parent));
        }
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

    /// The list is of structs: `serializeWhole` writes every other one.
    pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
        if (comptime !isStructType(Child)) unreachable;
        // Without a field, the list is the payload of an untagged union at the root.
        try self.ensureValueContext();
        self.depth = try document.deeper(self.depth, error.TomlNestingTooDeep);
        if (len == 0) return error.EmptyTomlArrayOfTables;
    }

    pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
        _ = Child;
        _ = index;
        const field_name = if (self.array_table_field_len != 0)
            self.array_table_field_stack[self.array_table_field_len - 1]
        else
            self.current_field.?;
        try self.writeTableHeader(field_name, true);
        self.pushTable(field_name);
    }

    pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
        _ = Child;
        _ = index;
        self.popTable();
        self.wrote_anything = true;
    }

    pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
        _ = Child;
        _ = len;
        self.depth -= 1;
    }

    fn ensureValueContext(self: *Self) !void {
        if (self.current_field == null) return error.TomlInvalidTopLevelType;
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

    fn pushTable(self: *Self, field_name: []const u8) void {
        self.table_path[self.table_path_len] = field_name;
        self.table_path_len += 1;
    }

    fn popTable(self: *Self) void {
        self.table_path_len -= 1;
    }

    fn pushArrayTableField(self: *Self, field_name: []const u8) void {
        self.array_table_field_stack[self.array_table_field_len] = field_name;
        self.array_table_field_len += 1;
    }

    fn popArrayTableField(self: *Self) void {
        self.array_table_field_len -= 1;
    }
};

/// Writes a value on one line: a list as `[a, b]` and a struct as an inline table, `{ x = 1, y = 2 }`.
const InlineSerializer = struct {
    writer: *std.Io.Writer,
    depth: usize,
    /// The struct being written has no member yet.
    first_member: bool = true,

    const Self = @This();

    pub const native_format: typed.NativeFormat = .toml;

    pub fn emitNull(self: *Self) !void {
        _ = self;
        return error.TomlNullUnsupported;
    }

    pub fn emitTimestamp(self: *Self, value: Timestamp) !void {
        try writeTimestamp(self.writer, value);
    }

    pub fn emitNative(self: *Self, value: Local) !void {
        try writeLocal(self.writer, value.text);
    }

    pub fn emitBool(self: *Self, value: bool) !void {
        try writeBool(self.writer, value);
    }

    pub fn emitInteger(self: *Self, value: anytype) !void {
        try writeInteger(self.writer, value);
    }

    pub fn emitFloat(self: *Self, value: anytype) !void {
        try writeFloat(self.writer, value);
    }

    pub fn emitString(self: *Self, value: []const u8) !void {
        try writeBasicString(self.writer, value);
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

    pub fn beginStruct(self: *Self, comptime T: type) !void {
        _ = T;
        self.depth = try document.deeper(self.depth, error.TomlNestingTooDeep);
        try self.writer.writeByte('{');
        self.first_member = true;
    }

    pub fn beginStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !bool {
        _ = Parent;
        _ = FieldType;
        try self.writer.writeAll(if (self.first_member) " " else ", ");
        try writeKey(self.writer, name);
        try self.writer.writeAll(" = ");
        return true;
    }

    pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {
        _ = Parent;
        _ = name;
        _ = FieldType;
        self.first_member = false;
    }

    pub fn endStruct(self: *Self, comptime T: type) !void {
        _ = T;
        try self.writer.writeAll(if (self.first_member) "}" else " }");
        self.depth -= 1;
    }

    pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
        _ = Child;
        _ = len;
        self.depth = try document.deeper(self.depth, error.TomlNestingTooDeep);
        try self.writer.writeByte('[');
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
        _ = len;
        try self.writer.writeByte(']');
        self.depth -= 1;
    }
};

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

/// Whether a value of `T` is written as a table. A `ByteString` is text, and a struct by position an array.
/// The compile errors of a member that no TOML document holds. The walk compiles `TomlSerializer` for every struct that is
/// written, one that goes into an inline table too.
fn assertMember(comptime Parent: type, comptime name: []const u8, comptime FieldType: type) void {
    meta.requireUtf8Name(Parent, name);
    if (writesOnlyNull(FieldType)) @compileError("TOML has no null, and `" ++ name ++ "` is always one: " ++ @typeName(Parent));
}

/// Whether every value of `T` is written as a null: an untagged union whose only variant takes null.
fn writesOnlyNull(comptime T: type) bool {
    if (@typeInfo(T) != .@"union" or meta.unionRepr(T) != .untagged) return false;
    for (@typeInfo(T).@"union".field_types) |Payload| {
        if (Payload != void) return false;
    }
    return true;
}

fn isEmptyListOfTables(comptime T: type) bool {
    return @typeInfo(T) == .array and @typeInfo(T).array.len == 0 and isStructType(@typeInfo(T).array.child);
}

fn isStructType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| T != typed.ByteString and T != Timestamp and !typed.isNativeItem(T) and !info.is_tuple and info.layout != .@"packed" and meta.structRepr(T) != .array,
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
    var start: usize = 0;
    for (bytes, 0..) |byte, index| {
        switch (byte) {
            0x00...0x1f, '"', '\\', 0x7f => {
                try writer.writeAll(bytes[start..index]);
                try writeEscapedTomlByte(writer, byte);
                start = index + 1;
            },
            else => {},
        }
    }
    try writer.writeAll(bytes[start..]);
    try writer.writeByte('"');
}

/// An offset date-time, in UTC.
pub fn writeTimestamp(writer: *std.Io.Writer, value: Timestamp) !void {
    var buffer: [Timestamp.max_text]u8 = undefined;
    try writer.writeAll(try value.format(&buffer));
}

/// A local date-time, date or time as it is, refused unless the reader takes the whole of it as one (`error.InvalidNative`).
pub fn writeLocal(writer: *std.Io.Writer, text: []const u8) !void {
    if (!read_impl.isLocal(text)) return error.InvalidNative;
    try writer.writeAll(text);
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
    // Checked, not converted: the text of a 128-bit integer takes several times as long to make.
    _ = std.math.cast(i128, value) orelse return error.IntegerOverflow;
    try writer.print("{d}", .{value});
}

/// A float as a TOML float, which always has a point or an exponent (`2.0`, `1e+39`: not `2`, an integer, nor the digits of
/// `1e39`, which no reader takes); `inf`, `-inf` and `nan` are TOML's own words.
pub fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    const held = if (@TypeOf(value) == comptime_float) typed.comptimeF64(value) else value;
    if (std.math.isNan(held)) {
        try writer.writeAll("nan");
        return;
    }
    if (std.math.isInf(held)) {
        try writer.writeAll(if (held < 0) "-inf" else "inf");
        return;
    }
    var buffer: [json_format.float_text_pointed_max]u8 = undefined;
    try writer.writeAll(json_format.floatTextPointed(&buffer, held));
}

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
