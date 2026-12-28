//! Optional runtime value tree for self-describing formats.
//!
//! The typed path remains the default fast path for `zerde`. This module is an
//! explicit escape hatch for cases such as transcoding, inspection, tooling,
//! and format-to-format conversion when no Zig schema is available up front.
//!
//! A read refuses an object or map that names a key twice, in every format and at any depth, skipped values included:
//! `error.DuplicateField`, except ZON, which reports `error.ParseZon`. A JSON name is compared as
//! decoded text (`a` and `\u0061` are one name).

const std = @import("std");
const Allocator = std.mem.Allocator;
const bulk = @import("bulk.zig");
const number_text = @import("number_text.zig");
const document = @import("document.zig");
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const Uuid = @import("uuid.zig").Uuid;
const bson_format = @import("bson.zig");
const cbor_format = @import("cbor.zig");
const json_format = @import("json.zig");
const msgpack_format = @import("msgpack.zig");
const toml_format = @import("toml.zig");
const yaml_format = @import("yaml.zig");
const zon_format = @import("zon.zig");

const Number = typed.Number;
const StringToken = typed.StringToken;
const ValueKind = typed.ValueKind;

pub const Bytes = struct {
    bytes: []const u8,
    allocated: bool,

    fn fromTokenOwned(allocator: Allocator, token: StringToken) !Bytes {
        if (token.allocated) {
            return .{
                .bytes = token.bytes,
                .allocated = true,
            };
        }

        return .{
            .bytes = try allocator.dupe(u8, token.bytes),
            .allocated = true,
        };
    }

    pub fn deinit(self: Bytes, allocator: Allocator) void {
        if (self.allocated) allocator.free(@constCast(self.bytes));
    }

    pub fn eql(self: Bytes, other: Bytes) bool {
        return std.mem.eql(u8, self.bytes, other.bytes);
    }
};

pub const Entry = struct {
    key: Bytes,
    value: Value,
};

/// An item of one format's own, which a `Value` keeps as it is. The bytes are freed by `deinit` when they are `allocated`.
///
/// The slice and the flag are fields here and not a `Bytes`, whose padding `kind` could not use: `Value` would have 48 bytes.
pub const Native = struct {
    bytes: []const u8,
    allocated: bool,
    kind: Kind,

    /// The format whose item it is, with the type byte that the format keeps beside the bytes.
    pub const Kind = union(enum) {
        /// A tagged item, as `cbor.Raw` holds one.
        cbor,
        /// An extension of this type, as `msgpack.Ext`.
        msgpack: i8,
        /// An element of this type, as `bson.Element`.
        bson: u8,
        /// A local date-time, date or time, as `toml.Local`.
        toml,
    };

    fn deinit(self: Native, allocator: Allocator) void {
        Bytes.deinit(.{ .bytes = self.bytes, .allocated = self.allocated }, allocator);
    }

    fn eql(self: Native, other: Native) bool {
        return std.meta.eql(self.kind, other.kind) and std.mem.eql(u8, self.bytes, other.bytes);
    }
};

pub const Value = union(enum) {
    null,
    bool: bool,
    integer: i128,
    float: f64,
    string: Bytes,
    bytes: Bytes,
    array: []Value,
    object: []Entry,
    /// An instant: what the format's form for a time says (CBOR tag 0 or 1, the MessagePack timestamp, a BSON datetime). A
    /// text stays a `string`.
    timestamp: Timestamp,
    /// A UUID: what the format's form for one says (CBOR tag 37, a BSON binary of subtype 4). A text stays a `string`, and
    /// bytes without the mark stay `bytes`.
    uuid: Uuid,
    /// An item that only its own format can write.
    native: Native,

    pub fn deinit(self: *Value, allocator: Allocator) void {
        switch (self.*) {
            .null, .bool, .integer, .float, .timestamp, .uuid => {},
            .native => |native| native.deinit(allocator),
            .string => |token| token.deinit(allocator),
            .bytes => |token| token.deinit(allocator),
            .array => |items| {
                for (items) |*item| item.deinit(allocator);
                allocator.free(items);
            },
            .object => |entries| {
                for (entries) |*entry| {
                    entry.key.deinit(allocator);
                    entry.value.deinit(allocator);
                }
                allocator.free(entries);
            },
        }
        self.* = undefined;
    }

    pub fn eql(self: Value, other: Value) bool {
        switch (self) {
            .null => return other == .null,
            .timestamp => |lhs| return other == .timestamp and lhs.nanoseconds == other.timestamp.nanoseconds,
            .uuid => |lhs| return other == .uuid and std.mem.eql(u8, &lhs.bytes, &other.uuid.bytes),
            .native => |lhs| return other == .native and lhs.eql(other.native),
            .bool => |lhs| return switch (other) {
                .bool => |rhs| lhs == rhs,
                else => false,
            },
            .integer => |lhs| return switch (other) {
                .integer => |rhs| lhs == rhs,
                else => false,
            },
            .float => |lhs| return switch (other) {
                .float => |rhs| lhs == rhs,
                else => false,
            },
            .string => |lhs| return switch (other) {
                .string => |rhs| lhs.eql(rhs),
                else => false,
            },
            .bytes => |lhs| return switch (other) {
                .bytes => |rhs| lhs.eql(rhs),
                else => false,
            },
            .array => |lhs| return switch (other) {
                .array => |rhs| blk: {
                    if (lhs.len != rhs.len) break :blk false;
                    for (lhs, rhs) |lhs_item, rhs_item| {
                        if (!lhs_item.eql(rhs_item)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            },
            .object => |lhs| return switch (other) {
                .object => |rhs| blk: {
                    if (lhs.len != rhs.len) break :blk false;
                    for (lhs, rhs) |lhs_entry, rhs_entry| {
                        if (!lhs_entry.key.eql(rhs_entry.key)) break :blk false;
                        if (!lhs_entry.value.eql(rhs_entry.value)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            },
        }
    }
};

comptime {
    // An array holds one for each item, and an object one beside each key, so this size is most of what a read of a large
    // document takes in memory and time.
    std.debug.assert(@sizeOf(Value) <= 32);
}

pub fn deserialize(comptime Format: type, allocator: Allocator, reader: *std.Io.Reader) !Value {
    return deserializeWith(Format, allocator, reader, .{});
}

pub fn deserializeWith(
    comptime Format: type,
    allocator: Allocator,
    reader: *std.Io.Reader,
    comptime format_cfg: anytype,
) !Value {
    if (!@hasDecl(Format, "readerDeserializer")) {
        @compileError("format " ++ @typeName(Format) ++ " does not implement readerDeserializer()");
    }

    var deserializer = try Format.readerDeserializer(allocator, reader, format_cfg);
    defer if (@hasDecl(@TypeOf(deserializer), "deinit")) deserializer.deinit(allocator);

    return readWhole(allocator, &deserializer);
}

pub fn parseSlice(comptime Format: type, allocator: Allocator, input: []const u8) !Value {
    return parseSliceWith(Format, allocator, input, .{});
}

pub fn parseSliceWith(
    comptime Format: type,
    allocator: Allocator,
    input: []const u8,
    comptime format_cfg: anytype,
) !Value {
    if (!@hasDecl(Format, "sliceDeserializer")) {
        @compileError("format " ++ @typeName(Format) ++ " does not implement sliceDeserializer()");
    }

    var deserializer = try Format.sliceDeserializer(allocator, input, format_cfg);
    defer if (@hasDecl(@TypeOf(deserializer), "deinit")) deserializer.deinit(allocator);

    return readWhole(allocator, &deserializer);
}

/// Reads one value and then ends the input: the value is released when that fails.
fn readWhole(allocator: Allocator, deserializer: anytype) !Value {
    var value = try parseFromDeserializer(allocator, deserializer);
    errdefer value.deinit(allocator);
    if (@hasDecl(@TypeOf(deserializer.*), "finish")) try deserializer.finish();
    return value;
}

/// Writes `value` in `Format`, with the format's own defaults. JSON has none for bytes, which a `Value` can hold, so a write to
/// JSON is `serializeWith`.
pub fn serialize(comptime Format: type, writer: *std.Io.Writer, value: Value) !void {
    if (Format == json_format) @compileError("a Value can hold bytes, and JSON has no byte type: write it with value.serializeWith, with `bytes` in the options (.string, .base64, .base64url or .list)");
    if (Format == toml_format) return writeToml(writer, value);
    if (Format == yaml_format) return writeYaml(writer, value);
    if (Format == cbor_format) return writeCbor(writer, value, 0);
    if (Format == bson_format) return writeBson(writer, value);
    if (Format == msgpack_format) return writeMsgpack(writer, value, 0);
    if (Format == zon_format) return writeZon(writer, value);
    @compileError("zerde.Value serialization is only supported for JSON, TOML, YAML, ZON, CBOR, BSON, and MessagePack");
}

/// The options of a dynamic write to JSON.
const JsonOptions = struct {
    /// How byte strings are written (`meta.BytesEncoding`), which a write states.
    bytes: meta.BytesEncoding,
    /// Write RFC 8785 (JCS) text through a canonical `json.ValueWriter`: keys in UTF-16 order, numbers as ECMAScript writes
    /// them and only when that text carries the exact value (`error.InexactNumber`, as `json.serializeCanonical` has it). A
    /// repeated key is `error.DuplicateField`. It allocates, to sort each object.
    canonical: bool = false,
};

/// The options of a dynamic write to CBOR.
const CborOptions = struct {
    /// Write the core deterministic encoding (`cbor.WriteConfig.deterministic`): map keys sorted, a time as text without a
    /// tag, and a tagged item of CBOR's own refused (`error.UnexpectedTag`). It allocates, to sort each map.
    deterministic: bool = false,
};

/// The options of a dynamic write to a format that takes none.
const NoOptions = struct {};

/// `serialize` with the options of the format: for JSON `bytes`, which it needs, and `canonical` (`JsonOptions`); for CBOR
/// `deterministic` (`CborOptions`); for YAML `indent_width` (`yaml.WriteConfig`); no other format takes one. Only a
/// canonical JSON write and a deterministic CBOR write allocate.
pub fn serializeWith(allocator: Allocator, comptime Format: type, writer: *std.Io.Writer, value: Value, comptime format_cfg: anytype) !void {
    if (Format == cbor_format) {
        comptime meta.checkOptions(CborOptions, format_cfg, &.{});
        if (comptime !(meta.hasField(@TypeOf(format_cfg), "deterministic") and format_cfg.deterministic)) return writeCbor(writer, value, 0);
        var out = cbor_format.valueWriter(allocator, writer, .{ .deterministic = true });
        defer out.deinit();
        try writeSorted(&out, value);
        return out.finish();
    }
    if (Format == yaml_format) {
        comptime meta.checkOptions(yaml_format.WriteConfig, format_cfg, &.{});
        return writeYamlValue(writer, value, 0, comptime yaml_format.effectiveIndentWidth(format_cfg));
    }
    if (Format != json_format) {
        comptime meta.checkOptions(NoOptions, format_cfg, &.{});
        return serialize(Format, writer, value);
    }
    comptime meta.checkOptions(JsonOptions, format_cfg, &.{});
    const bytes = comptime meta.callBytes(format_cfg) orelse
        @compileError("a Value can hold bytes, and JSON has no byte type: set `bytes` (.string, .base64, .base64url or .list) in the options of value.serializeWith");
    if (comptime !(meta.hasField(@TypeOf(format_cfg), "canonical") and format_cfg.canonical)) return writeJson(writer, value, 0, bytes);
    var out = json_format.valueWriter(allocator, writer, .{ .canonical = true, .bytes = bytes });
    defer out.deinit();
    try writeSorted(&out, value);
    try out.finish();
}

fn parseFromDeserializer(allocator: Allocator, deserializer: anytype) anyerror!Value {
    const DeserializerType = @TypeOf(deserializer.*);
    // An item of the format's own has no kind.
    if (comptime @hasDecl(DeserializerType, "atNative")) if (try deserializer.atNative()) return deserializer.readDynamicNative(allocator);
    return switch (try deserializer.peekKind()) {
        .null => blk: {
            try deserializer.readNull();
            break :blk .null;
        },
        .bool => .{ .bool = try deserializer.readBool() },
        .number => switch (try deserializer.readNumber()) {
            .integer => |value| .{ .integer = value },
            .float => |value| .{ .float = value },
        },
        .string => blk: {
            const token = try deserializer.readString(allocator);
            break :blk .{ .string = try Bytes.fromTokenOwned(allocator, token) };
        },
        .bytes => blk: {
            if (@hasDecl(DeserializerType, "readBytes")) {
                const token = try deserializer.readBytes(allocator);
                break :blk .{ .bytes = try Bytes.fromTokenOwned(allocator, token) };
            }

            const token = try deserializer.readString(allocator);
            break :blk .{ .string = try Bytes.fromTokenOwned(allocator, token) };
        },
        .array => try parseArrayValue(allocator, deserializer),
        .object => try parseObjectValue(allocator, deserializer),
    };
}

fn parseArrayValue(allocator: Allocator, deserializer: anytype) anyerror!Value {
    var items: std.ArrayList(Value) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    if (@hasDecl(@TypeOf(deserializer.*), "beginArrayLen")) {
        _ = try deserializer.beginArrayLen();
    } else {
        try deserializer.beginArray();
    }

    while (try deserializer.nextArrayItem()) {
        var item = try parseFromDeserializer(allocator, deserializer);
        errdefer item.deinit(allocator);
        try items.append(allocator, item);
    }

    return .{ .array = try items.toOwnedSlice(allocator) };
}

fn parseObjectValue(allocator: Allocator, deserializer: anytype) anyerror!Value {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*entry| {
            entry.key.deinit(allocator);
            entry.value.deinit(allocator);
        }
        entries.deinit(allocator);
    }

    try deserializer.beginObject();
    while (try deserializer.nextObjectField(allocator)) |field_token| {
        const key = try Bytes.fromTokenOwned(allocator, field_token);
        errdefer key.deinit(allocator);

        const value = try parseFromDeserializer(allocator, deserializer);
        errdefer {
            var tmp = value;
            tmp.deinit(allocator);
        }

        try entries.append(allocator, .{
            .key = key,
            .value = value,
        });
    }

    return .{ .object = try entries.toOwnedSlice(allocator) };
}

/// `depth` containers are open around the value.
fn writeJson(writer: *std.Io.Writer, value: Value, depth: usize, comptime encoding: meta.BytesEncoding) anyerror!void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |b| try bulk.writeBool(writer, b),
        .integer => |n| try number_text.writeDecimal(writer, n),
        .float => |n| {
            // With a point or an exponent, so that it reads back as a float.
            if (!std.math.isFinite(n)) return error.NonFiniteFloat;
            try json_format.writeFloatPointed(writer, n);
        },
        .string => |s| try json_format.writeEscapedString(writer, s.bytes),
        .timestamp => |time| {
            var buffer: [Timestamp.max_text]u8 = undefined;
            try json_format.writeEscapedString(writer, try time.format(&buffer));
        },
        .uuid => |id| try json_format.writeEscapedString(writer, &id.text()),
        .native => return error.NativeValue,
        .bytes => |bytes| {
            if (encoding == .list) _ = try document.deeper(depth, error.JsonNestingTooDeep);
            try json_format.writeBytesText(writer, encoding, bytes.bytes);
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.JsonNestingTooDeep);
            try writer.writeByte('[');
            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeByte(',');
                try writeJson(writer, item, inner, encoding);
            }
            try writer.writeByte(']');
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.JsonNestingTooDeep);
            try writer.writeByte('{');
            for (entries, 0..) |entry, index| {
                if (index != 0) try writer.writeByte(',');
                try json_format.writeEscapedString(writer, entry.key.bytes);
                try writer.writeByte(':');
                try writeJson(writer, entry.value, inner, encoding);
            }
            try writer.writeByte('}');
        },
    }
}

/// Writes `value` into a `ValueWriter` that sorts each map: canonical JSON or deterministic CBOR.
fn writeSorted(out: anytype, value: Value) anyerror!void {
    switch (value) {
        .null => try out.writeNull(),
        .bool => |b| try out.writeBool(b),
        .integer => |n| try out.writeInt(n),
        .float => |n| try out.writeFloat(n),
        .string => |s| try out.writeText(s.bytes),
        .bytes => |bytes| try out.writeBytes(bytes.bytes),
        .timestamp => |time| {
            var buffer: [Timestamp.max_text]u8 = undefined;
            try out.writeText(try time.format(&buffer));
        },
        // As the typed write has it: the deterministic encoding of CBOR has no tag.
        .uuid => |id| if (comptime @TypeOf(out) == *cbor_format.ValueWriter) try out.writeBytes(&id.bytes) else try out.writeText(&id.text()),
        .native => |native| {
            // A tagged item of CBOR's own is checked as in any write, and a deterministic encoding has no tag.
            if (comptime @TypeOf(out) == *cbor_format.ValueWriter) if (native.kind == .cbor) {
                var discard: std.Io.Writer.Discarding = .init(&.{});
                try cbor_format.writeNativeItem(&discard.writer, native.bytes, out.depth);
                return error.UnexpectedTag;
            };
            return error.NativeValue;
        },
        .array => |items| {
            try out.beginArray();
            for (items) |item| try writeSorted(out, item);
            try out.endArray();
        },
        .object => |entries| {
            try out.beginMap();
            for (entries) |entry| {
                try out.writeText(entry.key.bytes);
                try writeSorted(out, entry.value);
            }
            try out.endMap();
        },
    }
}

fn writeYaml(writer: *std.Io.Writer, value: Value) !void {
    try writeYamlValue(writer, value, 0, yaml_format.effectiveIndentWidth(yaml_format.WriteConfig{}));
}

/// `depth` containers are open around the value. Each indents by `width` columns.
fn writeYamlValue(writer: *std.Io.Writer, value: Value, depth: usize, comptime width: usize) anyerror!void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |b| try bulk.writeBool(writer, b),
        .integer => |n| try number_text.writeDecimal(writer, n),
        .float => |n| try yaml_format.writeFloat(writer, n),
        .string => |s| try yaml_format.writeQuotedString(writer, s.bytes),
        .timestamp => |time| {
            var buffer: [Timestamp.max_text]u8 = undefined;
            try yaml_format.writeQuotedString(writer, try time.format(&buffer));
        },
        .uuid => |id| try yaml_format.writeQuotedString(writer, &id.text()),
        .native => return error.NativeValue,
        .bytes => |bytes| {
            _ = try document.deeper(depth, error.YamlNestingTooDeep);
            try json_format.writeByteArray(writer, bytes.bytes, ", ");
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.YamlNestingTooDeep);
            if (items.len == 0) {
                try writer.writeAll("[]");
                return;
            }

            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeByte('\n');
                try writeIndent(writer, width * depth);
                try writer.writeByte('-');
                try writer.writeByte(if (isYamlInline(item)) ' ' else '\n');
                try writeYamlValue(writer, item, inner, width);
            }
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.YamlNestingTooDeep);
            if (entries.len == 0) {
                try writer.writeAll("{}");
                return;
            }

            for (entries, 0..) |entry, index| {
                if (index != 0) try writer.writeByte('\n');
                try writeIndent(writer, width * depth);
                try yaml_format.writeQuotedString(writer, entry.key.bytes);
                try writer.writeByte(':');
                try writer.writeByte(if (isYamlInline(entry.value)) ' ' else '\n');
                try writeYamlValue(writer, entry.value, inner, width);
            }
        },
    }
}

fn writeToml(writer: *std.Io.Writer, value: Value) !void {
    if (value != .object) return error.TomlInvalidTopLevelType;

    var tables: TomlTables = .{ .writer = writer };
    try tables.write(null, value.object, 1);
}

/// The most bytes of the path in a table header, as written. A table or a list of tables with a longer one is written inline. Every item
/// of a list of tables repeats the path, so without a bound the output grows with the square of the value.
const toml_path_max = 128;

/// The path of a table that is written with a header.
const TomlPath = struct {
    parent: ?*const TomlPath,
    key: []const u8,
    /// Its length as written.
    len: u64,

    /// The path of the member `entry` of the table at `parent`, null when it has no header of its own: it is written as `key = value`.
    fn of(parent: ?*const TomlPath, entry: Entry) !?TomlPath {
        if (entry.value != .object and !isTomlArrayOfTables(entry.value)) return null;
        var counter: std.Io.Writer.Discarding = .init(&.{});
        try toml_format.writeKey(&counter.writer, entry.key.bytes);
        const len = counter.fullCount() + if (parent) |path| path.len + 1 else 0;
        return if (len > toml_path_max) null else .{ .parent = parent, .key = entry.key.bytes, .len = len };
    }

    /// Each key takes at least a byte and a dot, so this recurses at most `toml_path_max / 2` times.
    fn write(self: *const TomlPath, writer: *std.Io.Writer) !void {
        if (self.parent) |parent| {
            try parent.write(writer);
            try writer.writeByte('.');
        }
        try toml_format.writeKey(writer, self.key);
    }
};

/// Writes the tables that have a header, and the root.
const TomlTables = struct {
    writer: *std.Io.Writer,
    wrote_anything: bool = false,

    /// The members of the table at `path`, which is the root when null. `depth` containers are open, this table included.
    fn write(self: *TomlTables, path: ?*const TomlPath, entries: []const Entry, depth: usize) anyerror!void {
        for (entries) |entry| {
            if (try TomlPath.of(path, entry) != null) continue;
            try writeTomlMember(self.writer, entry, depth);
            try self.writer.writeByte('\n');
            self.wrote_anything = true;
        }

        for (entries) |entry| {
            const child = try TomlPath.of(path, entry) orelse continue;
            const inner = try document.deeper(depth, error.TomlNestingTooDeep);
            switch (entry.value) {
                .object => |members| {
                    try self.writeHeader(&child, "[", "]\n");
                    try self.write(&child, members, inner);
                },
                .array => |items| for (items) |item| {
                    try self.writeHeader(&child, "[[", "]]\n");
                    try self.write(&child, item.object, try document.deeper(inner, error.TomlNestingTooDeep));
                },
                else => unreachable, // `TomlPath.of` gave a path
            }
        }
    }

    fn writeHeader(self: *TomlTables, path: *const TomlPath, open: []const u8, close: []const u8) !void {
        if (self.wrote_anything) try self.writer.writeByte('\n');
        try self.writer.writeAll(open);
        try path.write(self.writer);
        try self.writer.writeAll(close);
        self.wrote_anything = true;
    }
};

fn writeTomlMember(writer: *std.Io.Writer, entry: Entry, depth: usize) !void {
    try toml_format.writeKey(writer, entry.key.bytes);
    try writer.writeAll(" = ");
    try writeTomlInline(writer, entry.value, depth);
}

fn writeTomlInline(writer: *std.Io.Writer, value: Value, depth: usize) anyerror!void {
    switch (value) {
        .null => return error.TomlNullUnsupported,
        .bool => |b| try bulk.writeBool(writer, b),
        .integer => |n| try number_text.writeDecimal(writer, n),
        .float => |n| try toml_format.writeFloat(writer, n),
        .string => |s| try toml_format.writeBasicString(writer, s.bytes),
        .timestamp => |time| try toml_format.writeTimestamp(writer, time),
        .uuid => |id| try toml_format.writeBasicString(writer, &id.text()),
        .native => |native| switch (native.kind) {
            .toml => try toml_format.writeLocal(writer, native.bytes),
            else => return error.NativeValue,
        },
        .bytes => |bytes| {
            _ = try document.deeper(depth, error.TomlNestingTooDeep);
            try json_format.writeByteArray(writer, bytes.bytes, ", ");
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.TomlNestingTooDeep);
            try writer.writeByte('[');
            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeAll(", ");
                try writeTomlInline(writer, item, inner);
            }
            try writer.writeByte(']');
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.TomlNestingTooDeep);
            try writer.writeByte('{');
            for (entries, 0..) |entry, index| {
                try writer.writeAll(if (index == 0) " " else ", ");
                try writeTomlMember(writer, entry, inner);
            }
            try writer.writeAll(if (entries.len == 0) "}" else " }");
        },
    }
}

/// `depth` containers are open around the value.
fn writeCbor(writer: *std.Io.Writer, value: Value, depth: usize) anyerror!void {
    switch (value) {
        .null => try writer.writeByte(0xf6),
        .bool => |b| try writer.writeByte(if (b) 0xf5 else 0xf4),
        .integer => |n| try cbor_format.writeInt(writer, n),
        .float => |n| try cbor_format.writeFloat(writer, n),
        .string => |s| try cbor_format.encodeText(writer, s.bytes, false),
        .timestamp => |time| {
            var buffer: [Timestamp.max_text]u8 = undefined;
            const text = try time.format(&buffer);
            // Tag 0, as the typed write has it.
            try writer.writeByte(0xc0);
            try cbor_format.encodeText(writer, text, false);
        },
        .uuid => |id| try cbor_format.writeUuid(writer, id),
        .native => |native| switch (native.kind) {
            .cbor => try cbor_format.writeNativeItem(writer, native.bytes, depth),
            else => return error.NativeValue,
        },
        .bytes => |bytes| {
            try cbor_format.writeMajorValue(writer, 2, bytes.bytes.len);
            try writer.writeAll(bytes.bytes);
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.CborNestingTooDeep);
            try cbor_format.writeMajorValue(writer, 4, items.len);
            for (items) |item| try writeCbor(writer, item, inner);
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.CborNestingTooDeep);
            try cbor_format.writeMajorValue(writer, 5, entries.len);
            for (entries) |entry| {
                try cbor_format.encodeText(writer, entry.key.bytes, false);
                try writeCbor(writer, entry.value, inner);
            }
        },
    }
}

/// `depth` containers are open around the value.
fn writeMsgpack(writer: *std.Io.Writer, value: Value, depth: usize) anyerror!void {
    switch (value) {
        .null => try writer.writeByte(0xc0),
        .bool => |b| try writer.writeByte(if (b) 0xc3 else 0xc2),
        .integer => |n| try msgpack_format.writeInt(writer, n),
        .float => |n| try msgpack_format.writeFloat(writer, n),
        .string => |s| try msgpack_format.writeText(writer, s.bytes, false),
        .timestamp => |time| try msgpack_format.writeTimestamp(writer, time),
        .uuid => |id| {
            try msgpack_format.writeBinHeader(writer, id.bytes.len);
            try writer.writeAll(&id.bytes);
        },
        .native => |native| switch (native.kind) {
            // The timestamp's type has a variant of its own.
            .msgpack => |kind| if (kind == -1) return error.InvalidNative else try msgpack_format.writeExt(writer, kind, native.bytes),
            else => return error.NativeValue,
        },
        .bytes => |bytes| {
            try msgpack_format.writeBinHeader(writer, bytes.bytes.len);
            try writer.writeAll(bytes.bytes);
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.MsgpackNestingTooDeep);
            try msgpack_format.writeArrayHeader(writer, items.len);
            for (items) |item| try writeMsgpack(writer, item, inner);
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.MsgpackNestingTooDeep);
            try msgpack_format.writeMapHeader(writer, entries.len);
            for (entries) |entry| {
                try msgpack_format.writeText(writer, entry.key.bytes, false);
                try writeMsgpack(writer, entry.value, inner);
            }
        },
    }
}

fn writeZon(writer: *std.Io.Writer, value: Value) !void {
    var serializer: std.zon.Serializer = .{
        .writer = writer,
        .options = .{ .whitespace = false },
    };
    try writeZonValue(&serializer, value, 0);
}

/// `depth` containers are open around the value.
fn writeZonValue(serializer: *std.zon.Serializer, value: Value, depth: usize) anyerror!void {
    switch (value) {
        .null => try serializer.writer.writeAll("null"),
        .bool => |bool_value| try bulk.writeBool(serializer.writer, bool_value),
        .integer => |integer_value| try serializer.int(integer_value),
        .float => |float_value| if (std.math.isFinite(float_value)) {
            // With a point or an exponent, so that it reads back as a float.
            try json_format.writeFloatPointed(serializer.writer, float_value);
        } else try serializer.float(float_value),
        .string => |token| try zon_format.writeText(serializer, token.bytes),
        .timestamp => |time| {
            var buffer: [Timestamp.max_text]u8 = undefined;
            try zon_format.writeText(serializer, try time.format(&buffer));
        },
        .uuid => |id| try zon_format.writeText(serializer, &id.text()),
        .native => return error.NativeValue,
        .bytes => |token| {
            _ = try document.deeper(depth, error.ZonNestingTooDeep);
            var tuple = try serializer.beginTuple(.{
                .whitespace_style = .{ .fields = token.bytes.len },
            });
            for (token.bytes) |byte| {
                try tuple.field(byte, .{});
            }
            try tuple.end();
        },
        .array => |items| {
            const inner = try document.deeper(depth, error.ZonNestingTooDeep);
            var tuple = try serializer.beginTuple(.{
                .whitespace_style = .{ .fields = items.len },
            });
            for (items) |item| {
                try tuple.fieldPrefix();
                try writeZonValue(serializer, item, inner);
            }
            try tuple.end();
        },
        .object => |entries| {
            const inner = try document.deeper(depth, error.ZonNestingTooDeep);
            var object = try serializer.beginStruct(.{
                .whitespace_style = .{ .fields = entries.len },
            });
            for (entries) |entry| {
                // Zig has no name for an empty key or one that holds a NUL byte.
                if (entry.key.bytes.len == 0 or std.mem.indexOfScalar(u8, entry.key.bytes, 0) != null) return error.InvalidZonKey;
                if (!bulk.validUtf8(entry.key.bytes)) return error.InvalidUtf8;
                try object.fieldPrefix(entry.key.bytes);
                try writeZonValue(serializer, entry.value, inner);
            }
            try object.end();
        },
    }
}

fn writeBson(writer: *std.Io.Writer, value: Value) !void {
    if (value != .object) return error.BsonRootMustBeDocument;

    // The format's `append` functions allocate from this.
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer buffer.deinit(std.heap.page_allocator);

    try appendBsonContainer(&buffer, value, 0);
    try writer.writeAll(buffer.items);
}

/// Appends the document of an object, or of an array, whose keys are the indexes of its items. `depth` containers are open around it.
fn appendBsonContainer(buffer: *std.ArrayListUnmanaged(u8), value: Value, depth: usize) anyerror!void {
    const inner = try document.deeper(depth, error.BsonNestingTooDeep);
    const start = buffer.items.len;
    try bson_format.appendInt32Payload(buffer, 0);
    switch (value) {
        .object => |entries| for (entries) |entry| {
            // A key ends at its NUL byte.
            if (std.mem.indexOfScalar(u8, entry.key.bytes, 0) != null) return error.InvalidBsonKey;
            if (!bulk.validUtf8(entry.key.bytes)) return error.InvalidUtf8;
            try appendBsonElement(buffer, .{ .field = entry.key.bytes }, entry.value, inner);
        },
        .array => |items| for (items, 0..) |item, index| try appendBsonElement(buffer, .{ .array_index = index }, item, inner),
        else => unreachable,
    }
    try buffer.append(std.heap.page_allocator, 0x00);
    try bson_format.writeInt32Prefix(buffer.items[start..][0..4], buffer.items.len - start);
}

fn appendBsonElement(buffer: *std.ArrayListUnmanaged(u8), slot: bson_format.ElementSlot, value: Value, depth: usize) anyerror!void {
    const allocator = std.heap.page_allocator;
    switch (value) {
        .null => try bson_format.appendElementHeader(buffer, .null, slot),
        .bool => |b| {
            try bson_format.appendElementHeader(buffer, .bool, slot);
            try buffer.append(allocator, @intFromBool(b));
        },
        .integer => |n| {
            var bytes: [8]u8 = undefined;
            const encoded = try bson_format.encodeInteger(&bytes, n);
            try bson_format.appendElementHeader(buffer, encoded.tag, slot);
            try buffer.appendSlice(allocator, encoded.bytes);
        },
        .float => |n| {
            try bson_format.appendElementHeader(buffer, .double, slot);
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, @bitCast(n), .little);
            try buffer.appendSlice(allocator, &bytes);
        },
        .string => |text| {
            try bson_format.appendElementHeader(buffer, .string, slot);
            try bson_format.appendText(buffer, text.bytes, false);
        },
        .timestamp => |time| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(i64, &bytes, try bson_format.milliseconds(time), .little);
            try bson_format.appendElementHeader(buffer, .datetime, slot);
            try buffer.appendSlice(allocator, &bytes);
        },
        .uuid => |id| try bson_format.appendBinary(buffer, slot, bson_format.uuid_subtype, &id.bytes),
        .native => |native| switch (native.kind) {
            .bson => |kind| {
                if (hasVariant(kind, native.bytes)) return error.InvalidNative;
                try bson_format.appendChecked(buffer, kind, slot, native.bytes, depth);
            },
            else => return error.NativeValue,
        },
        // Subtype 0: bytes of no particular kind.
        .bytes => |data| try bson_format.appendBinary(buffer, slot, 0x00, data.bytes),
        .array => {
            try bson_format.appendElementHeader(buffer, .array, slot);
            try appendBsonContainer(buffer, value, depth);
        },
        .object => {
            try bson_format.appendElementHeader(buffer, .document, slot);
            try appendBsonContainer(buffer, value, depth);
        },
    }
}

/// Whether a `Value` has a variant of its own for a BSON element of type `kind` with the payload `data`, so that it is no
/// native item: a double, a string, a document, an array, a boolean, a datetime, a null, an integer, or a binary of subtype 0,
/// 2 or 4.
fn hasVariant(kind: u8, data: []const u8) bool {
    return switch (kind) {
        0x01, 0x02, 0x03, 0x04, 0x08, 0x09, 0x0a, 0x10, 0x12 => true,
        0x05 => data.len > 4 and (data[4] == 0x00 or data[4] == 0x02 or data[4] == bson_format.uuid_subtype),
        else => false,
    };
}

fn isTomlArrayOfTables(value: Value) bool {
    if (value != .array or value.array.len == 0) return false;
    for (value.array) |item| {
        if (item != .object) return false;
    }
    return true;
}

fn isYamlInline(value: Value) bool {
    return switch (value) {
        .null, .bool, .integer, .float, .string, .bytes, .timestamp, .uuid, .native => true,
        .array => |items| items.len == 0,
        .object => |entries| entries.len == 0,
    };
}

fn writeIndent(writer: *std.Io.Writer, indent: usize) !void {
    for (0..indent) |_| try writer.writeByte(' ');
}

test "Value roundtrips across self-describing formats" {
    const allocator = std.testing.allocator;
    const input =
        \\{"name":"Franky","bounty":394000000,"shipwright":true,"ratio":1.5,"weapons":["beam","cola"],"dock":{"mode":7},"ports":[{"name":"left"},{"name":"right"}]}
    ;

    const source = try parseSlice(json_format, allocator, input);
    defer {
        var tmp = source;
        tmp.deinit(allocator);
    }

    inline for (.{
        json_format,
        toml_format,
        yaml_format,
        cbor_format,
        bson_format,
        msgpack_format,
    }) |Format| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        try serializeWith(allocator, Format, &out.writer, source, if (Format == json_format) .{ .bytes = .list } else .{});

        const reparsed = try parseSlice(Format, allocator, out.written());
        defer {
            var tmp = reparsed;
            tmp.deinit(allocator);
        }

        try std.testing.expect(source.eql(reparsed));
    }
}
