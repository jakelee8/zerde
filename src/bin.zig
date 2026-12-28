//! Compact schema-driven binary backend.
//!
//! Unlike the self-describing text and document formats, `zerde.bin` relies on
//! the caller's `T` as the schema. Struct fields are encoded in declaration
//! order, optionals use a one-byte presence marker, integers use varint
//! encoding, and strings/byte slices are length-prefixed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const typed = @import("typed.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const meta = @import("meta.zig");
const bulk = @import("bulk.zig");
const StringToken = typed.StringToken;

pub const FieldCase = meta.FieldCase;
pub const ReadConfig = struct {
    limits: meta.Limits = .{},
    borrow_strings: bool = false,
    /// Skips the UTF-8 check of text and keys, for input that has been checked already.
    trusted_text: bool = false,
};
pub const WriteConfig = struct {
    /// Skips the UTF-8 check of the text a write is given, for text that is known to be valid.
    trusted_text: bool = false,
};
pub const ParseError = anyerror;

/// The bytes state no member's name: they are read by position, against the reader's type. So the typed layer writes every
/// member of a struct, in declaration order, whatever the options that leave one out or order them by name say, and the
/// serializer and deserializer types say the same.
pub const has_no_names = true;

const ArrayFrame = struct {
    remaining: usize,
};

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) BinSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return BinSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !BinDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    return BinDeserializer(@TypeOf(cfg)).initOwned(input, cfg);
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !BinDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    _ = allocator;
    return BinDeserializer(@TypeOf(cfg)).initBorrowed(input, cfg);
}

pub fn BinSerializer(comptime Config: type) type {
    return struct {
        /// A union is the number of its tag and its payload, and no member is left out (the module's `has_no_names`).
        pub const has_no_names = true;

        writer: *std.Io.Writer,
        cfg: Config,

        const Self = @This();

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn emitNull(self: *Self) !void {
            _ = self.cfg;
            try self.writer.writeByte(0x00);
        }

        pub fn beginOptional(self: *Self, present: bool) !void {
            try self.writer.writeByte(if (present) 0x01 else 0x00);
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.writer.writeByte(if (value) 0x01 else 0x00);
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            try writeInteger(self.writer, value);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            try writeFloat(self.writer, value);
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(value)) return error.InvalidUtf8;
            try writeVarUInt(self.writer, value.len);
            try self.writer.writeAll(value);
        }

        /// Bytes are not text: any are written.
        pub fn emitBytes(self: *Self, value: []const u8) !void {
            try writeVarUInt(self.writer, value.len);
            try self.writer.writeAll(value);
        }

        pub fn emitEnum(self: *Self, comptime _: type, value: anytype) !void {
            try self.emitInteger(@backingInt(value));
        }

        /// The seconds as an `i64` and the nanoseconds as a `u32`.
        pub fn emitTimestamp(self: *Self, value: Timestamp) !void {
            const parts = try value.split();
            try self.emitInteger(parts.seconds);
            try self.emitInteger(@as(u32, parts.nanoseconds));
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = self;
            _ = T;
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

        pub fn beginStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !bool {
            _ = self;
            _ = Parent;
            _ = name;
            _ = FieldType;
            return true;
        }

        pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {
            _ = self;
            _ = Parent;
            _ = name;
            _ = FieldType;
        }

        pub fn endStruct(self: *Self, comptime T: type) !void {
            _ = self;
            _ = T;
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            try writeVarUInt(self.writer, len);
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = self;
            _ = Child;
            _ = len;
        }
    };
}

pub fn BinDeserializer(comptime Config: type) type {
    return struct {
        /// A union is the number of its tag and its payload, and no member is left out (the module's `has_no_names`).
        pub const has_no_names = true;
        pub const has_no_wide_floats = true;

        input: []const u8,
        cfg: Config,
        index: usize = 0,
        owns_input: bool,
        can_borrow_strings: bool,
        array_stack: [meta.max_nesting]ArrayFrame = undefined,
        array_stack_len: usize = 0,
        /// The pointers being read into: with the open arrays, the nesting of the value.
        pointer_depth: usize = 0,
        /// What the lists of items that take no input have claimed of `max_input_bytes`.
        claimed: usize = 0,
        max_depth: meta.Held(Config, "max_depth"),
        max_string_len: meta.Held(Config, "max_string_len"),
        /// What is left of `max_items`: each value that is read takes one.
        items_left: meta.Held(Config, "max_items"),

        const Self = @This();

        fn initBorrowed(input: []const u8, cfg: Config) Self {
            return init(input, cfg, false);
        }

        fn initOwned(input: []const u8, cfg: Config) Self {
            return init(input, cfg, true);
        }

        fn init(input: []const u8, cfg: Config, owns_input: bool) Self {
            return .{
                .input = input,
                .cfg = cfg,
                .owns_input = owns_input,
                .can_borrow_strings = !owns_input and effectiveBorrowStrings(cfg),
                .max_depth = .of(cfg),
                .max_string_len = .of(cfg),
                .items_left = .of(cfg),
            };
        }

        pub fn maxStringLen(self: *const Self) usize {
            return self.max_string_len.get();
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.owns_input) allocator.free(@constCast(self.input));
        }

        pub fn finish(self: *Self) !void {
            _ = self.cfg;
            if (self.array_stack_len != 0) return error.InvalidBinaryState;
            if (self.index != self.input.len) return error.TrailingCharacters;
        }

        pub fn borrowStrings(self: *Self) bool {
            return self.can_borrow_strings;
        }

        pub fn errorOffset(self: *Self) usize {
            return self.index;
        }

        /// The bytes not read yet, and the containers open: what bounds the memory a stated length gets (`sizing.firstItems`).
        pub fn bytesLeft(self: *Self) usize {
            return self.input.len - self.index;
        }

        pub fn openDepth(self: *Self) usize {
            return self.array_stack_len + self.pointer_depth;
        }

        /// The typed layer reads the target of a `*T` between these two. A recursive type is bounded here, as the input
        /// states no type of its own that would end it.
        pub fn enterPointer(self: *Self) !void {
            try self.checkNesting();
            self.pointer_depth += 1;
        }

        pub fn leavePointer(self: *Self) void {
            self.pointer_depth -= 1;
        }

        fn checkNesting(self: *Self) !void {
            if (self.openDepth() >= self.max_depth.get()) return error.BinaryNestingTooDeep;
        }

        /// A list whose items take no input is held by no byte of it. All of them together may take `limits.max_input_bytes`,
        /// each item counted with the `weight` of its memory, and as one at least.
        pub fn claimFreeItems(self: *Self, count: usize, weight: usize) !void {
            if (count > (meta.limitOf(self.cfg, "max_input_bytes") - self.claimed) / weight) return error.LengthOutOfBounds;
            self.claimed += count * weight;
        }

        /// A null counts as a value; a value that is present is counted when it is read.
        pub fn readOptionalPresent(self: *Self) !bool {
            return switch (try self.readByte()) {
                0x00 => {
                    try self.items_left.take(1);
                    return false;
                },
                0x01 => true,
                else => error.InvalidOptionalTag,
            };
        }

        pub fn readBool(self: *Self) !bool {
            try self.items_left.take(1);
            return switch (try self.readByte()) {
                0x00 => false,
                0x01 => true,
                else => error.UnexpectedType,
            };
        }

        pub fn readInt(self: *Self, comptime T: type) !T {
            try self.items_left.take(1);
            return self.decodeInt(T);
        }

        /// The integer of `readInt`, which a time and a tag are made of.
        fn decodeInt(self: *Self, comptime T: type) !T {
            return switch (@typeInfo(T)) {
                .comptime_int => blk: {
                    const value = try self.decodeInt(i64);
                    break :blk value;
                },
                .int => |info| blk: {
                    if (info.signedness == .unsigned) {
                        const value = try self.readVarUInt();
                        break :blk std.math.cast(T, value) orelse error.IntegerOverflow;
                    }

                    const value = try self.readVarInt();
                    break :blk std.math.cast(T, value) orelse error.IntegerOverflow;
                },
                else => @compileError("readInt reads an integer, not " ++ @typeName(T)),
            };
        }

        pub fn readFloat(self: *Self, comptime T: type) !T {
            try self.items_left.take(1);
            return self.decodeFloat(T);
        }

        fn decodeFloat(self: *Self, comptime T: type) !T {
            return switch (@typeInfo(T)) {
                .comptime_float => @as(T, @floatCast(try self.decodeFloat(f64))),
                .float => |info| switch (info.bits) {
                    16 => @as(T, @bitCast(try self.readLittle(u16))),
                    32 => @as(T, @bitCast(try self.readLittle(u32))),
                    64 => @as(T, @bitCast(try self.readLittle(u64))),
                    else => typed.wideFloat(T),
                },
                else => @compileError("readFloat reads a float, not " ++ @typeName(T)),
            };
        }

        pub fn readEnumTag(self: *Self, comptime T: type) !T {
            const tag_type = @typeInfo(T).@"enum".tag_type;
            // A union's tag counts as the union, whose payload counts for itself.
            const raw = try self.readInt(tag_type);
            return std.enums.fromInt(T, raw) orelse error.InvalidEnumTag;
        }

        pub fn readTimestamp(self: *Self, allocator: Allocator) !Timestamp {
            _ = allocator;
            try self.items_left.take(1);
            const seconds = try self.decodeInt(i64);
            return Timestamp.join(seconds, try self.decodeInt(u32));
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            try self.items_left.take(1);
            const token = try self.readLengthPrefixedBytes(allocator);
            if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(token.bytes)) return error.InvalidUtf8;
            return token;
        }

        /// A byte field is a byte string, and nothing else (`typed.ByteItem`).
        pub fn readByteItem(self: *Self, allocator: Allocator, comptime max: usize) !typed.ByteItem {
            _ = max;
            try self.items_left.take(1);
            return .{ .bytes = try self.readLengthPrefixedBytes(allocator) };
        }

        pub fn beginArray(self: *Self) !void {
            _ = try self.beginArrayLen();
        }

        /// The format has no null in place of a list (`typed.ListStart`).
        pub fn beginList(self: *Self) !typed.ListStart {
            return .{ .items = try self.beginArrayLen() };
        }

        pub fn beginArrayLen(self: *Self) !?usize {
            try self.items_left.take(1);
            const len = try self.readLen();
            try self.checkNesting();
            self.array_stack[self.array_stack_len] = .{ .remaining = len };
            self.array_stack_len += 1;
            return len;
        }

        pub fn nextArrayItem(self: *Self) !bool {
            const frame = self.currentArray();
            if (frame.remaining == 0) {
                self.array_stack_len -= 1;
                return false;
            }
            frame.remaining -= 1;
            return true;
        }

        pub fn finishKnownLenArray(self: *Self) !void {
            if (self.array_stack_len == 0) return error.InvalidBinaryState;
            self.array_stack_len -= 1;
        }

        pub fn beginStructOrdered(self: *Self, comptime T: type) !void {
            _ = T;
            try self.items_left.take(1);
        }

        pub fn endStructOrdered(self: *Self, comptime T: type) !void {
            _ = self;
            _ = T;
        }

        fn readLengthPrefixedBytes(self: *Self, allocator: Allocator) !StringToken {
            _ = allocator;
            const len = try self.readLen();
            if (len > self.max_string_len.get()) return error.StringTooLong;
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            const bytes = self.input[self.index .. self.index + len];
            self.index += len;

            return .{
                .bytes = bytes,
                .allocated = false,
            };
        }

        fn readLen(self: *Self) !usize {
            return std.math.cast(usize, try self.readVarUInt()) orelse error.IntegerOverflow;
        }

        fn readVarUInt(self: *Self) !u64 {
            var shift: u6 = 0;
            var value: u64 = 0;

            while (true) {
                const byte = try self.readByte();
                // The tenth byte holds the one bit left of 64, and no byte follows it.
                if (shift == 63 and byte > 1) return error.IntegerOverflow;
                value |= @as(u64, byte & 0x7f) << shift;
                if ((byte & 0x80) == 0) break;
                shift += 7;
            }

            return value;
        }

        fn readVarInt(self: *Self) !i64 {
            const zigzag = try self.readVarUInt();
            return @bitCast((zigzag >> 1) ^ (0 -% (zigzag & 1)));
        }

        fn readByte(self: *Self) !u8 {
            if (self.index >= self.input.len) return error.UnexpectedEndOfInput;
            const byte = self.input[self.index];
            self.index += 1;
            return byte;
        }

        fn readLittle(self: *Self, comptime T: type) !T {
            var buffer: [@sizeOf(T)]u8 = undefined;
            if (self.input.len - self.index < buffer.len) return error.UnexpectedEndOfInput;
            @memcpy(&buffer, self.input[self.index .. self.index + buffer.len]);
            self.index += buffer.len;
            return std.mem.readInt(T, &buffer, .little);
        }

        fn currentArray(self: *Self) *ArrayFrame {
            return &self.array_stack[self.array_stack_len - 1];
        }
    };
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
    deserializer.can_borrow_strings = true;
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

fn writeInteger(writer: *std.Io.Writer, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .comptime_int => {
            if (value >= 0) {
                try writeVarUInt(writer, std.math.cast(u64, value) orelse return error.IntegerOverflow);
            } else {
                try writeVarInt(writer, std.math.cast(i64, value) orelse return error.IntegerOverflow);
            }
        },
        .int => |info| {
            if (info.signedness == .unsigned) {
                try writeVarUInt(writer, std.math.cast(u64, value) orelse return error.IntegerOverflow);
            } else {
                try writeVarInt(writer, std.math.cast(i64, value) orelse return error.IntegerOverflow);
            }
        },
        else => comptime unreachable,
    }
}

fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .comptime_float => try writeLittle(writer, @as(u64, @bitCast(typed.comptimeF64(value)))),
        .float => |info| switch (info.bits) {
            16 => try writeLittle(writer, @as(u16, @bitCast(value))),
            32 => try writeLittle(writer, @as(u32, @bitCast(value))),
            64 => try writeLittle(writer, @as(u64, @bitCast(value))),
            else => typed.wideFloat(@TypeOf(value)),
        },
        else => comptime unreachable,
    }
}

fn writeVarUInt(writer: *std.Io.Writer, value: u64) !void {
    var current = value;
    while (true) {
        var byte: u8 = @truncate(current & 0x7f);
        current >>= 7;
        if (current != 0) byte |= 0x80;
        try writer.writeByte(byte);
        if (current == 0) break;
    }
}

fn writeVarInt(writer: *std.Io.Writer, value: i64) !void {
    const zigzag: u64 = @bitCast((value << 1) ^ (value >> 63));
    try writeVarUInt(writer, zigzag);
}

fn writeLittle(writer: *std.Io.Writer, value: anytype) !void {
    const Int = @TypeOf(value);
    var buffer: [@sizeOf(Int)]u8 = undefined;
    inline for (0..buffer.len) |index| {
        buffer[index] = @as(u8, @truncate(value >> @as(std.math.Log2Int(Int), @intCast(index * 8))));
    }
    try writer.writeAll(&buffer);
}

fn effectiveBorrowStrings(cfg: anytype) bool {
    if (comptime meta.hasField(@TypeOf(cfg), "borrow_strings")) return cfg.borrow_strings;
    return false;
}

fn effectiveTrustedText(cfg: anytype) bool {
    if (comptime meta.hasField(@TypeOf(cfg), "trusted_text")) return cfg.trusted_text;
    return false;
}

test "serialize and parse struct to binary" {
    const Example = struct {
        first_name: []const u8,
        active: bool,
        kind: enum(u8) {
            admin,
            member,
        },
        note: ?[]const u8,
        samples: [3]u16,
        metadata: struct {
            account_id: u64,
        },
    };

    const expected = Example{
        .first_name = "Ada",
        .active = true,
        .kind = .admin,
        .note = null,
        .samples = .{ 3, 5, 8 },
        .metadata = .{
            .account_id = 42,
        },
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serialize(&out.writer, expected);

    const decoded = try parseSlice(Example, std.testing.allocator, out.written());
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualDeep(expected, decoded);
}

test "parseSliceAliased reuses binary string bytes from input" {
    const Example = struct {
        message: []const u8,
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serialize(&out.writer, Example{ .message = "Nami" });

    const decoded = try parseSliceAliased(Example, std.testing.allocator, out.written());
    try std.testing.expectEqualStrings("Nami", decoded.message);

    const begin = @intFromPtr(out.written().ptr);
    const end = begin + out.written().len;
    const ptr = @intFromPtr(decoded.message.ptr);
    try std.testing.expect(ptr >= begin and ptr < end);
}

test "parseSlice keeps binary strings owned at the typed edge" {
    const Example = struct {
        message: []const u8,
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serialize(&out.writer, Example{ .message = "Nami" });

    const decoded = try parseSlice(Example, std.testing.allocator, out.written());
    defer typed.free(std.testing.allocator, decoded);
    try std.testing.expectEqualStrings("Nami", decoded.message);

    const begin = @intFromPtr(out.written().ptr);
    const end = begin + out.written().len;
    const ptr = @intFromPtr(decoded.message.ptr);
    try std.testing.expect(ptr < begin or ptr >= end);
}
