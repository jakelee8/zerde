//! MessagePack backend for the typed walk.
//!
//! This backend targets the common JSON-like subset of MessagePack:
//! nil, booleans, integers, floats, strings, byte strings, arrays, and maps.
//! It keeps the typed walk format-agnostic while still emitting direct,
//! length-prefixed MessagePack containers without a runtime intermediate tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const value_mod = @import("value.zig");
const bulk = @import("bulk.zig");
const repeat = @import("repeat.zig");
const untagged = @import("untagged.zig");
const Number = typed.Number;

/// A byte string is a kind of its own, apart from text, and a write puts out every enum as its number (a read takes its name
/// too).
const format_form: untagged.Form = .{ .byte_strings = true, .enums_are_numbers = true };
pub const form = format_form;
const ObjectFieldLookup = typed.ObjectFieldLookup;
const StringToken = typed.StringToken;
const ValueKind = typed.ValueKind;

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

const ContainerKind = enum {
    array,
    object,
};

const Container = struct {
    kind: ContainerKind,
    remaining: usize,
    /// Where a map's keys start in the repeat record.
    keys: usize = 0,
};

/// A map key the deserializer has read; keys of different kinds are never equal. A string or a number is compared by its
/// value, so two spellings of one are one key. Only a skipped map holds anything but `text`.
pub const RecordedKey = union(enum) {
    /// The payload of a string.
    text: []const u8,
    /// The payload of a byte string.
    bytes: []const u8,
    integer: i128,
    /// The bits of the value as an `f64`.
    float: u64,
    /// The whole encoded item: nil, a bool, an array, a map or an extension.
    other: []const u8,
};

fn recordedOrder(a: RecordedKey, b: RecordedKey) std.math.Order {
    const Kind = std.meta.Tag(RecordedKey);
    const kinds = std.math.order(@backingInt(@as(Kind, a)), @backingInt(@as(Kind, b)));
    if (kinds != .eq) return kinds;
    return switch (a) {
        .text => |payload| std.mem.order(u8, payload, b.text),
        .bytes => |payload| std.mem.order(u8, payload, b.bytes),
        .integer => |value| std.math.order(value, b.integer),
        .float => |bits| std.math.order(bits, b.float),
        .other => |item| std.mem.order(u8, item, b.other),
    };
}

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) MsgpackSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return MsgpackSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !MsgpackDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    errdefer allocator.free(input);
    return MsgpackDeserializer(@TypeOf(cfg)).initOwned(allocator, input, cfg, try countRoot(cfg));
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !MsgpackDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return MsgpackDeserializer(@TypeOf(cfg)).initBorrowed(allocator, input, cfg, try countRoot(cfg));
}

/// What is left of `max_items` behind the root; what a container holds is counted at its head.
fn countRoot(cfg: anytype) error{TooManyItems}!meta.Held(@TypeOf(cfg), "max_items") {
    var left: meta.Held(@TypeOf(cfg), "max_items") = .of(cfg);
    try left.take(1);
    return left;
}

pub fn MsgpackSerializer(comptime Config: type) type {
    return struct {
        writer: *std.Io.Writer,
        cfg: Config,

        const Self = @This();

        pub const form = format_form;
        pub const native_format: typed.NativeFormat = .msgpack;

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn emitNull(self: *Self) !void {
            _ = self.cfg;
            try self.writer.writeByte(0xc0);
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.writer.writeByte(if (value) 0xc3 else 0xc2);
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            try writeInt(self.writer, value);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            try writeFloat(self.writer, value);
        }

        /// A `msgpack.Ext`, the one item of its own.
        pub fn emitNative(self: *Self, value: Ext) !void {
            try writeExt(self.writer, value.type, value.data);
        }

        pub fn emitTimestamp(self: *Self, value: Timestamp) !void {
            try writeTimestamp(self.writer, value);
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            try writeText(self.writer, value, effectiveTrustedText(self.cfg));
        }

        pub fn emitBytes(self: *Self, value: []const u8) !void {
            try writeBinHeader(self.writer, value.len);
            try self.writer.writeAll(value);
        }

        pub fn emitEnum(self: *Self, comptime _: type, value: anytype) !void {
            try self.emitInteger(@backingInt(value));
        }

        pub fn serializeWhole(self: *Self, comptime T: type, value: T, comptime cfg: anytype) !bool {
            _ = cfg;
            if (comptime !isInlineSequenceType(T)) return false;

            try writeInlineSequence(self, T, value);
            return true;
        }

        pub fn beginStructSized(self: *Self, comptime T: type, field_count: usize) !void {
            _ = T;
            try writeMapHeader(self.writer, field_count);
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = self;
            _ = T;
            return error.InvalidMsgpackState;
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
            _ = FieldType;
            try self.writeFieldName(Parent, name);
            return true;
        }

        pub fn beginStructFieldValue(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type, value: FieldType) !bool {
            try self.writeFieldName(Parent, name);

            if (try self.writeInlineValue(FieldType, value)) return false;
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
            try writeArrayHeader(self.writer, len);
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

        fn writeFieldName(self: *Self, comptime Parent: type, comptime name: []const u8) !void {
            comptime meta.requireUtf8Name(Parent, name);
            const encoded = comptime encodeFieldName(name);
            try self.writer.writeAll(&encoded);
        }

        fn writeInlineValue(self: *Self, comptime T: type, value: T) !bool {
            switch (@typeInfo(T)) {
                .bool => {
                    try self.emitBool(value);
                    return true;
                },
                .int, .comptime_int => {
                    try self.emitInteger(value);
                    return true;
                },
                .float, .comptime_float => {
                    try self.emitFloat(value);
                    return true;
                },
                .@"enum" => {
                    try self.emitEnum(T, value);
                    return true;
                },
                .@"struct" => {
                    if (comptime !meta.isPacked(T)) return false;
                    try self.emitInteger(meta.packedToInt(T, value));
                    return true;
                },
                .optional => {
                    if (value) |child| return try self.writeInlineValue(@TypeOf(child), child);
                    try self.emitNull();
                    return true;
                },
                .array => |info| {
                    if (info.child == u8) {
                        try self.emitBytes(value[0..]);
                        return true;
                    }
                    if (isInlineSequenceType(T)) {
                        try writeInlineSequence(self, T, value);
                        return true;
                    }
                    return false;
                },
                .pointer => |info| switch (info.size) {
                    .slice => {
                        if (info.child == u8) {
                            try self.emitString(value);
                            return true;
                        }
                        if (isInlineSequenceType(T)) {
                            try writeInlineSequence(self, T, value);
                            return true;
                        }
                        return false;
                    },
                    .one => {
                        if (comptime typed.isTextLiteral(info.child)) {
                            try self.emitString(value);
                            return true;
                        }
                        return try self.writeInlineValue(info.child, value.*);
                    },
                    else => return false,
                },
                else => return false,
            }
        }
    };
}

pub fn MsgpackDeserializer(comptime Config: type) type {
    return struct {
        pub const form = format_form;
        pub const native_format: typed.NativeFormat = .msgpack;
        pub const has_no_wide_floats = true;

        /// Where the key record is allocated: the allocator the deserializer was made with.
        allocator: Allocator,
        input: []const u8,
        cfg: Config,
        index: usize = 0,
        owns_input: bool,
        can_borrow_strings: bool,
        stack: [meta.max_nesting]Container = undefined,
        stack_len: usize = 0,
        /// The keys of the maps open, each checked for a repeat when its map closes.
        repeats: repeat.Record(RecordedKey, recordedOrder) = .{},
        max_depth: meta.Held(Config, "max_depth"),
        max_string_len: meta.Held(Config, "max_string_len"),
        /// What is left of `max_items`.
        items_left: meta.Held(Config, "max_items"),

        const Self = @This();

        fn initBorrowed(allocator: Allocator, input: []const u8, cfg: Config, items_left: meta.Held(Config, "max_items")) Self {
            return init(allocator, input, cfg, false, items_left);
        }

        fn initOwned(allocator: Allocator, input: []const u8, cfg: Config, items_left: meta.Held(Config, "max_items")) Self {
            return init(allocator, input, cfg, true, items_left);
        }

        inline fn init(allocator: Allocator, input: []const u8, cfg: Config, owns_input: bool, items_left: meta.Held(Config, "max_items")) Self {
            return .{
                .allocator = allocator,
                .input = input,
                .cfg = cfg,
                .owns_input = owns_input,
                .can_borrow_strings = !owns_input and effectiveBorrowStrings(cfg),
                .max_depth = .of(cfg),
                .max_string_len = .of(cfg),
                .items_left = items_left,
            };
        }

        pub fn maxStringLen(self: *const Self) usize {
            return self.max_string_len.get();
        }

        /// Refuses a text, a key or a byte string of `len` bytes.
        fn checkStringLen(self: *const Self, len: usize) error{StringTooLong}!void {
            if (len > self.max_string_len.get()) return error.StringTooLong;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.repeats.deinit(self.allocator);
            if (self.owns_input) allocator.free(@constCast(self.input));
        }

        pub fn finish(self: *Self) !void {
            _ = self.cfg;
            if (self.stack_len != 0) return error.InvalidMsgpackState;
            if (self.index != self.input.len) return error.TrailingCharacters;
        }

        pub fn borrowStrings(self: *Self) bool {
            return self.can_borrow_strings;
        }

        pub fn errorOffset(self: *Self) usize {
            return self.index;
        }

        pub fn peekKind(self: *Self) !ValueKind {
            const tag = try self.peekByte();
            return switch (classify(tag)) {
                .nil => .null,
                .boolean => .bool,
                .integer, .float => .number,
                .string => .string,
                .binary => .bytes,
                .array => .array,
                .map => .object,
                .extension => error.UnsupportedExtensionType,
                .invalid => error.UnexpectedToken,
            };
        }

        /// After `peekKind` said `.number`: whether the head is an integer that fits `T`, which is not taken.
        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {
            const at = self.index;
            defer self.index = at;
            const tag = try self.readByte();
            return classify(tag) == .integer and std.math.cast(T, try self.decodeInteger(tag)) != null;
        }

        /// Whether the next value is an extension, which has no kind.
        pub fn atNative(self: *Self) !bool {
            return classify(try self.peekByte()) == .extension;
        }

        /// A `msgpack.Ext`: any extension, whose data is the input's own bytes when the read aliases it.
        pub fn readNative(self: *Self, comptime T: type, allocator: Allocator) !T {
            comptime std.debug.assert(T == Ext);
            const extension = try self.readExtension();
            return .{ .type = extension.type, .data = if (self.can_borrow_strings) extension.data else try allocator.dupe(u8, extension.data) };
        }

        /// The next item, which is an extension, for a dynamic read: the timestamp one as a time, any other as it is.
        pub fn readDynamicNative(self: *Self, allocator: Allocator) !value_mod.Value {
            const start = self.index;
            const extension = try self.readExtension();
            if (extension.type == @as(i8, @bitCast(timestamp_type))) {
                self.index = start;
                return .{ .timestamp = try self.readTimestamp(allocator) };
            }
            return .{ .native = .{ .msgpack = .{ .type = extension.type, .data = .{ .bytes = try allocator.dupe(u8, extension.data), .allocated = true } } } };
        }

        fn readExtension(self: *Self) !struct { type: i8, data: []const u8 } {
            const tag = try self.readByte();
            switch (classify(tag)) {
                .extension => {},
                .invalid => return error.UnexpectedToken,
                else => return error.UnexpectedType,
            }
            const len = try self.extensionLen(tag);
            const kind: i8 = @bitCast(try self.readByte());
            // The data of an extension is bytes; that of a timestamp has one of three fixed lengths.
            if (kind != @as(i8, @bitCast(timestamp_type))) try self.checkStringLen(len);
            const start = self.index;
            try self.skipBytes(len);
            return .{ .type = kind, .data = self.input[start..self.index] };
        }

        /// A time: the extension -1 in any of its three lengths, or a text.
        pub fn readTimestamp(self: *Self, allocator: Allocator) !Timestamp {
            const tag = try self.peekByte();
            switch (classify(tag)) {
                .extension => {},
                .string => return typed.readTimestampText(allocator, self),
                .invalid => return error.UnexpectedToken,
                else => return error.UnexpectedType,
            }
            self.index += 1;
            const len = try self.extensionLen(tag);
            if (try self.readByte() != timestamp_type) return error.UnexpectedType;
            switch (len) {
                4 => return Timestamp.join(try self.readBig(u32), 0),
                8 => {
                    // 30 bits of nanoseconds above 34 bits of seconds.
                    const both = try self.readBig(u64);
                    return Timestamp.join(@intCast(both & std.math.maxInt(u34)), @intCast(both >> 34));
                },
                12 => {
                    const nanoseconds = try self.readBig(u32);
                    return Timestamp.join(@bitCast(try self.readBig(u64)), nanoseconds);
                },
                else => return error.InvalidTimestamp,
            }
        }

        /// The length of the data of the extension whose head byte is `tag`; its type byte comes next.
        fn extensionLen(self: *Self, tag: u8) !usize {
            return switch (tag) {
                0xc7 => try self.readByte(),
                0xc8 => try self.readBig(u16),
                0xc9 => try self.readBig(u32),
                // fixext 1, 2, 4, 8 and 16
                else => @as(usize, 1) << @intCast(tag - 0xd4),
            };
        }

        pub fn readNull(self: *Self) !void {
            const tag = try self.readByte();
            if (tag != 0xc0) return error.UnexpectedType;
        }

        pub fn readBool(self: *Self) !bool {
            return switch (try self.readByte()) {
                0xc2 => false,
                0xc3 => true,
                else => error.UnexpectedType,
            };
        }

        pub fn readNumber(self: *Self) !Number {
            const tag = try self.readByte();
            return switch (classify(tag)) {
                .integer => .{ .integer = try self.decodeInteger(tag) },
                .float => .{ .float = try self.decodeFloat(tag) },
                else => error.UnexpectedType,
            };
        }

        pub fn readInt(self: *Self, comptime T: type) !T {
            const tag = try self.readByte();
            return switch (classify(tag)) {
                .integer => castIntValue(T, try self.decodeInteger(tag)),
                else => error.UnexpectedType,
            };
        }

        pub fn readFloat(self: *Self, comptime T: type) !T {
            const tag = try self.readByte();
            return switch (classify(tag)) {
                .integer => try typed.narrowFloat(T, @floatFromInt(try self.decodeInteger(tag))),
                .float => try typed.narrowFloat(T, try self.decodeFloat(tag)),
                else => error.UnexpectedType,
            };
        }

        pub fn readEnumTag(self: *Self, comptime T: type) !T {
            const tag_type = @typeInfo(T).@"enum".tag_type;
            const tag = try self.readByte();
            return switch (classify(tag)) {
                .integer => blk: {
                    const raw = try castIntValue(tag_type, try self.decodeInteger(tag));
                    break :blk std.enums.fromInt(T, raw) orelse error.InvalidEnumTag;
                },
                .string => blk: {
                    const raw = try self.readBorrowedStringTagged(tag);
                    break :blk std.meta.stringToEnum(T, raw) orelse error.InvalidEnumTag;
                },
                else => error.UnexpectedType,
            };
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            const len = try self.readRawLenFor(.string);
            const token = try self.readStringLike(allocator, len);
            try self.checkText(token.bytes);
            return token;
        }

        pub fn readBytes(self: *Self, allocator: Allocator) !StringToken {
            const len = try self.readRawLenFor(.binary);
            return try self.readStringLike(allocator, len);
        }

        /// The head of a byte field (`typed.ByteItem`): a byte string, an array of integers or nil.
        pub inline fn readByteItem(self: *Self, allocator: Allocator, comptime max: usize) !typed.ByteItem {
            _ = max;
            const tag = try self.readByte();
            return switch (classify(tag)) {
                .binary => .{ .bytes = try self.readStringLike(allocator, try decodeRawLen(self, tag, .binary)) },
                .array => .{ .list = try self.openArray(tag) },
                .nil => .none,
                .extension => error.UnsupportedExtensionType,
                .invalid => error.UnexpectedToken,
                else => error.UnexpectedType,
            };
        }

        /// The bytes not read yet, and the containers open: what bounds the memory a stated length gets (`sizing.firstItems`).
        pub fn bytesLeft(self: *Self) usize {
            return self.input.len - self.index;
        }

        pub fn openDepth(self: *Self) usize {
            return self.stack_len;
        }

        /// The count of a container whose items take at least `per_item` bytes each: more than the input holds is refused at once.
        fn boundedLen(self: *Self, tag: u8, comptime kind: HeaderClass, per_item: usize) !usize {
            const len = try decodeContainerLen(self, tag, kind);
            if (len > self.bytesLeft() / per_item) return error.UnexpectedEndOfInput;
            return len;
        }

        pub fn beginArray(self: *Self) !void {
            _ = try self.beginArrayLen();
        }

        pub fn beginArrayLen(self: *Self) !?usize {
            return switch (try self.beginList()) {
                .items => |len| len,
                .none => error.UnexpectedType,
            };
        }

        /// The head of an array, or a nil in its place (`typed.ListStart`).
        pub inline fn beginList(self: *Self) !typed.ListStart {
            const tag = try self.readByte();
            if (classify(tag) != .array) {
                if (tag != 0xc0) return error.UnexpectedType;
                return .none;
            }
            return .{ .items = try self.openArray(tag) };
        }

        /// Begins the array whose head byte is `tag`, and gives its length.
        fn openArray(self: *Self, tag: u8) !usize {
            const len = try self.boundedLen(tag, .array, 1);
            try self.items_left.take(len);
            try self.push(.{
                .kind = .array,
                .remaining = len,
            });
            return len;
        }

        pub fn nextArrayItem(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .array) return error.InvalidMsgpackState;
            if (frame.remaining == 0) {
                _ = self.pop();
                return false;
            }
            frame.remaining -= 1;
            return true;
        }

        pub fn finishKnownLenArray(self: *Self) !void {
            const frame = self.current();
            if (frame.kind != .array) return error.InvalidMsgpackState;
            _ = self.pop();
        }

        pub fn beginObject(self: *Self) !void {
            if (!try self.beginMap()) return error.UnexpectedType;
        }

        /// The head of a map: false for a nil in its place (`typed.ListStart`).
        pub inline fn beginMap(self: *Self) !bool {
            const tag = try self.readByte();
            if (classify(tag) != .map) {
                if (tag != 0xc0) return error.UnexpectedType;
                return false;
            }
            const len = try self.boundedLen(tag, .map, 2);
            try self.takeEntries(len);
            try self.push(.{
                .kind = .object,
                .remaining = len,
                .keys = self.repeats.mark(),
            });
            return true;
        }

        /// The next key of the map being read, recorded for the repeat check when the map closes.
        pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {
            const token = (try self.nextSortedKey(allocator)) orelse return null;
            try self.repeats.add(self.allocator, .{ .text = token.bytes });
            return token;
        }

        /// The next key of a `SortedMap`, not recorded: the sorted map checks its own keys.
        pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {
            if (!try self.startKey()) return null;
            return try self.readString(allocator);
        }

        /// The next key of a struct's map, matched to one of `T`'s fields. A key that is no text names none, so it is
        /// `.unknown` as a text that no field has is.
        pub fn nextObjectFieldIndex(self: *Self, comptime T: type, comptime cfg: anytype) !ObjectFieldLookup {
            if (!try self.startKey()) return .end;
            // With unknown members denied and no extras the typed layer fails at once, so a record would only cost memory.
            const refused = comptime meta.effectiveDenyUnknownFields(T, cfg) and meta.extrasField(T) == null;
            const tag = try self.peekByte();
            if (classify(tag) != .string) {
                const other = try self.skipKey(self.stack_len);
                if (comptime !refused) try self.repeats.add(self.allocator, other);
                return .unknown;
            }
            self.index += 1;
            const key = try self.readBorrowedStringTagged(tag);
            // A key that names a field is UTF-8, as the name is.
            typed.requireUtf8FieldNames(T, cfg);
            if (typed.matchStructFieldIndex(T, cfg, key)) |index| return .{ .field_index = index };
            try self.checkText(key);
            if (comptime !refused) try self.repeats.add(self.allocator, .{ .text = key });
            return .unknown;
        }

        /// Whether the map being read has another key: false when its keys are used up, with the map closed.
        fn startKey(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .object) return error.InvalidMsgpackState;
            if (frame.remaining == 0) {
                try self.repeats.close(frame.keys);
                _ = self.pop();
                return false;
            }
            frame.remaining -= 1;
            return true;
        }

        pub fn skipValue(self: *Self, allocator: Allocator) !void {
            _ = allocator;
            try self.skipOne(self.stack_len);
        }

        fn decodeInteger(self: *Self, tag: u8) !i128 {
            return switch (tag) {
                0x00...0x7f => @as(i128, tag),
                0xe0...0xff => @as(i128, @as(i8, @bitCast(tag))),
                0xcc => @as(i128, try self.readByte()),
                0xcd => @as(i128, try self.readBig(u16)),
                0xce => @as(i128, try self.readBig(u32)),
                0xcf => @as(i128, @intCast(try self.readBig(u64))),
                0xd0 => @as(i128, @as(i8, @bitCast(try self.readByte()))),
                0xd1 => @as(i128, @as(i16, @bitCast(try self.readBig(u16)))),
                0xd2 => @as(i128, @as(i32, @bitCast(try self.readBig(u32)))),
                0xd3 => @as(i128, @as(i64, @bitCast(try self.readBig(u64)))),
                else => error.UnexpectedType,
            };
        }

        fn decodeFloat(self: *Self, tag: u8) !f64 {
            return switch (tag) {
                0xca => @as(f64, @floatCast(@as(f32, @bitCast(try self.readBig(u32))))),
                0xcb => @as(f64, @bitCast(try self.readBig(u64))),
                else => error.UnexpectedType,
            };
        }

        fn checkText(self: *Self, text: []const u8) !void {
            if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(text)) return error.InvalidUtf8;
        }

        fn readStringLike(self: *Self, allocator: Allocator, len: usize) !StringToken {
            _ = allocator;
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            const raw = self.input[self.index .. self.index + len];
            self.index += len;

            return .{
                .bytes = raw,
                .allocated = false,
            };
        }

        fn readBorrowedString(self: *Self) ![]const u8 {
            const len = try self.readRawLenFor(.string);
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            const raw = self.input[self.index .. self.index + len];
            self.index += len;
            return raw;
        }

        fn readBorrowedStringTagged(self: *Self, tag: u8) ![]const u8 {
            const len = try decodeRawLen(self, tag, .string);
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            const raw = self.input[self.index .. self.index + len];
            self.index += len;
            return raw;
        }

        fn readRawLenFor(self: *Self, expected: HeaderClass) !usize {
            const tag = try self.readByte();
            const actual = classify(tag);
            if (actual != expected) return error.UnexpectedType;
            return try decodeRawLen(self, tag, expected);
        }

        /// Steps over one value with `depth` containers open around it, refusing a map that repeats a key, at any depth.
        fn skipOne(self: *Self, depth: usize) anyerror!void {
            const tag = try self.readByte();
            switch (classify(tag)) {
                .nil, .boolean => {},
                .integer => _ = try self.decodeInteger(tag),
                .float => _ = try self.decodeFloat(tag),
                .string => try self.checkText(try self.readBorrowedStringTagged(tag)),
                .binary => try self.skipBytes(try decodeRawLen(self, tag, .binary)),
                .array => {
                    if (depth >= self.max_depth.get()) return error.MsgpackNestingTooDeep;
                    const len = try decodeContainerLen(self, tag, .array);
                    try self.items_left.take(len);
                    for (0..len) |_| try self.skipOne(depth + 1);
                },
                .map => {
                    if (depth >= self.max_depth.get()) return error.MsgpackNestingTooDeep;
                    const len = try decodeContainerLen(self, tag, .map);
                    try self.takeEntries(len);
                    const first = self.repeats.mark();
                    for (0..len) |_| {
                        const key = try self.skipKey(depth + 1);
                        try self.repeats.add(self.allocator, key);
                        try self.skipOne(depth + 1);
                    }
                    try self.repeats.close(first);
                },
                .extension => {
                    const len = try self.extensionLen(tag);
                    const kind = try self.readByte();
                    if (kind != timestamp_type) try self.checkStringLen(len);
                    try self.skipBytes(len);
                },
                .invalid => return error.UnexpectedToken,
            }
        }

        /// Steps over a key that no field or entry takes, and gives what the repeat check compares.
        fn skipKey(self: *Self, depth: usize) !RecordedKey {
            const start = self.index;
            const tag = try self.peekByte();
            switch (classify(tag)) {
                .string => {
                    const text = try self.readBorrowedString();
                    try self.checkText(text);
                    return .{ .text = text };
                },
                .binary => {
                    self.index += 1;
                    const len = try decodeRawLen(self, tag, .binary);
                    try self.skipBytes(len);
                    return .{ .bytes = self.input[self.index - len .. self.index] };
                },
                .integer => {
                    self.index += 1;
                    return .{ .integer = try self.decodeInteger(tag) };
                },
                .float => {
                    self.index += 1;
                    return .{ .float = @bitCast(try self.decodeFloat(tag)) };
                },
                else => {
                    try self.skipOne(depth);
                    return .{ .other = self.input[start..self.index] };
                },
            }
        }

        /// Counts the keys and values of a map of `len` entries, each on its own since their sum can pass a `usize`.
        fn takeEntries(self: *Self, len: usize) !void {
            try self.items_left.take(len);
            try self.items_left.take(len);
        }

        fn skipBytes(self: *Self, len: usize) !void {
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            self.index += len;
        }

        fn push(self: *Self, container: Container) !void {
            if (self.stack_len >= self.max_depth.get()) return error.MsgpackNestingTooDeep;
            self.stack[self.stack_len] = container;
            self.stack_len += 1;
        }

        fn pop(self: *Self) Container {
            self.stack_len -= 1;
            return self.stack[self.stack_len];
        }

        fn current(self: *Self) *Container {
            return &self.stack[self.stack_len - 1];
        }

        fn peekByte(self: *Self) !u8 {
            if (self.index >= self.input.len) return error.UnexpectedEndOfInput;
            return self.input[self.index];
        }

        fn readByte(self: *Self) !u8 {
            const byte = try self.peekByte();
            self.index += 1;
            return byte;
        }

        fn readBig(self: *Self, comptime T: type) !T {
            var bytes: [@sizeOf(T)]u8 = undefined;
            if (self.input.len - self.index < bytes.len) return error.UnexpectedEndOfInput;
            @memcpy(&bytes, self.input[self.index .. self.index + bytes.len]);
            self.index += bytes.len;
            return std.mem.readInt(T, &bytes, .big);
        }
    };
}

const HeaderClass = enum {
    nil,
    boolean,
    integer,
    float,
    string,
    binary,
    array,
    map,
    extension,
    invalid,
};

fn classify(tag: u8) HeaderClass {
    return switch (tag) {
        0x00...0x7f, 0xcc...0xcf, 0xd0...0xd3, 0xe0...0xff => .integer,
        0xc0 => .nil,
        0xc2, 0xc3 => .boolean,
        0xc4...0xc6 => .binary,
        0xca, 0xcb => .float,
        0xd9...0xdb, 0xa0...0xbf => .string,
        0xdc, 0xdd, 0x90...0x9f => .array,
        0xde, 0xdf, 0x80...0x8f => .map,
        0xc7...0xc9, 0xd4...0xd8 => .extension,
        0xc1 => .invalid,
    };
}

/// The length of the text or byte string whose head is `tag`, which every read and skip of one comes through.
fn decodeRawLen(deserializer: anytype, tag: u8, expected: HeaderClass) !usize {
    const len = try statedRawLen(deserializer, tag, expected);
    try deserializer.checkStringLen(len);
    return len;
}

fn statedRawLen(deserializer: anytype, tag: u8, expected: HeaderClass) !usize {
    if (expected == .string) {
        return switch (tag) {
            0xa0...0xbf => tag & 0x1f,
            0xd9 => std.math.cast(usize, try deserializer.readByte()) orelse error.LengthMismatch,
            0xda => std.math.cast(usize, try deserializer.readBig(u16)) orelse error.LengthMismatch,
            0xdb => std.math.cast(usize, try deserializer.readBig(u32)) orelse error.LengthMismatch,
            else => error.UnexpectedType,
        };
    }

    return switch (tag) {
        0xc4 => std.math.cast(usize, try deserializer.readByte()) orelse error.LengthMismatch,
        0xc5 => std.math.cast(usize, try deserializer.readBig(u16)) orelse error.LengthMismatch,
        0xc6 => std.math.cast(usize, try deserializer.readBig(u32)) orelse error.LengthMismatch,
        else => error.UnexpectedType,
    };
}

fn decodeContainerLen(deserializer: anytype, tag: u8, expected: HeaderClass) !usize {
    return switch (expected) {
        .array => switch (tag) {
            0x90...0x9f => tag & 0x0f,
            0xdc => std.math.cast(usize, try deserializer.readBig(u16)) orelse error.LengthMismatch,
            0xdd => std.math.cast(usize, try deserializer.readBig(u32)) orelse error.LengthMismatch,
            else => error.UnexpectedType,
        },
        .map => switch (tag) {
            0x80...0x8f => tag & 0x0f,
            0xde => std.math.cast(usize, try deserializer.readBig(u16)) orelse error.LengthMismatch,
            0xdf => std.math.cast(usize, try deserializer.readBig(u32)) orelse error.LengthMismatch,
            else => error.UnexpectedType,
        },
        else => error.UnexpectedType,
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
    deserializer.can_borrow_strings = true;
    defer deserializer.deinit(allocator);
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

pub fn writeInt(writer: *std.Io.Writer, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        // The sign of the value decides, not that of its type: an `i128` holds numbers that only a uint 64 does.
        .comptime_int, .int => if (value >= 0) {
            try writeUnsigned(writer, std.math.cast(u64, value) orelse return error.IntegerOverflow);
        } else {
            try writeSigned(writer, std.math.cast(i64, value) orelse return error.IntegerOverflow);
        },
        else => @compileError("writeInt writes an integer, not " ++ @typeName(@TypeOf(value))),
    }
}

fn writeUnsigned(writer: *std.Io.Writer, value: u64) !void {
    switch (value) {
        0...0x7f => try writer.writeByte(@as(u8, @intCast(value))),
        0x80...0xff => {
            try writer.writeByte(0xcc);
            try writer.writeByte(@as(u8, @intCast(value)));
        },
        0x0100...0xffff => {
            try writer.writeByte(0xcd);
            try writeBigEndian(writer, @as(u16, @intCast(value)));
        },
        0x0001_0000...0xffff_ffff => {
            try writer.writeByte(0xce);
            try writeBigEndian(writer, @as(u32, @intCast(value)));
        },
        else => {
            try writer.writeByte(0xcf);
            try writeBigEndian(writer, value);
        },
    }
}

fn writeSigned(writer: *std.Io.Writer, value: i64) !void {
    if (value >= 0) return writeUnsigned(writer, @as(u64, @intCast(value)));
    if (value >= -32) {
        try writer.writeByte(@as(u8, @bitCast(@as(i8, @intCast(value)))));
        return;
    }
    if (value >= std.math.minInt(i8) and value <= std.math.maxInt(i8)) {
        try writer.writeByte(0xd0);
        try writer.writeByte(@as(u8, @bitCast(@as(i8, @intCast(value)))));
        return;
    }
    if (value >= std.math.minInt(i16) and value <= std.math.maxInt(i16)) {
        try writer.writeByte(0xd1);
        try writeBigEndian(writer, @as(u16, @bitCast(@as(i16, @intCast(value)))));
        return;
    }
    if (value >= std.math.minInt(i32) and value <= std.math.maxInt(i32)) {
        try writer.writeByte(0xd2);
        try writeBigEndian(writer, @as(u32, @bitCast(@as(i32, @intCast(value)))));
        return;
    }
    try writer.writeByte(0xd3);
    try writeBigEndian(writer, @as(u64, @bitCast(value)));
}

pub fn writeFloat(writer: *std.Io.Writer, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .comptime_float => {
            try writer.writeByte(0xcb);
            try writeBigEndian(writer, @as(u64, @bitCast(typed.comptimeF64(value))));
        },
        .float => |info| switch (info.bits) {
            16, 32 => {
                try writer.writeByte(0xca);
                try writeBigEndian(writer, @as(u32, @bitCast(@as(f32, @floatCast(value)))));
            },
            64 => {
                try writer.writeByte(0xcb);
                try writeBigEndian(writer, @as(u64, @bitCast(value)));
            },
            else => typed.wideFloat(@TypeOf(value)),
        },
        else => @compileError("writeFloat writes a float, not " ++ @typeName(@TypeOf(value))),
    }
}

/// Writes `value` as a string, refused unless it is UTF-8 or `trusted`.
pub fn writeText(writer: *std.Io.Writer, value: []const u8, trusted: bool) !void {
    if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;
    try writeStrHeader(writer, value.len);
    try writer.writeAll(value);
}

fn writeStrHeader(writer: *std.Io.Writer, len: usize) !void {
    switch (len) {
        0...31 => try writer.writeByte(0xa0 | @as(u8, @intCast(len))),
        32...0xff => {
            try writer.writeByte(0xd9);
            try writer.writeByte(@as(u8, @intCast(len)));
        },
        0x0100...0xffff => {
            try writer.writeByte(0xda);
            try writeBigEndian(writer, @as(u16, @intCast(len)));
        },
        else => {
            try writer.writeByte(0xdb);
            try writeBigEndian(writer, @as(u32, @intCast(std.math.cast(u32, len) orelse return error.LengthMismatch)));
        },
    }
}

/// The type byte of the timestamp extension, -1.
const timestamp_type: u8 = 0xff;

/// Writes `value` as the timestamp extension, in the shortest of its three forms that holds it.
pub fn writeTimestamp(writer: *std.Io.Writer, value: Timestamp) !void {
    const parts = try value.split();
    if (parts.seconds >= 0 and parts.seconds <= std.math.maxInt(u34)) {
        const both = @as(u64, parts.nanoseconds) << 34 | @as(u64, @intCast(parts.seconds));
        if (both <= std.math.maxInt(u32)) {
            try writer.writeAll(&.{ 0xd6, timestamp_type });
            try writeBigEndian(writer, @as(u32, @intCast(both)));
        } else {
            try writer.writeAll(&.{ 0xd7, timestamp_type });
            try writeBigEndian(writer, both);
        }
        return;
    }
    try writer.writeAll(&.{ 0xc7, 12, timestamp_type });
    try writeBigEndian(writer, @as(u32, parts.nanoseconds));
    try writeBigEndian(writer, @as(u64, @bitCast(parts.seconds)));
}

/// An extension: its type and its data. A read takes any type, the timestamp's -1 included.
pub const Ext = struct {
    type: i8,
    data: []const u8,

    pub const zerde_native: typed.NativeFormat = .msgpack;
};

/// Writes an extension with the shortest head that its length has.
pub fn writeExt(writer: *std.Io.Writer, kind: i8, data: []const u8) !void {
    switch (data.len) {
        1 => try writer.writeByte(0xd4),
        2 => try writer.writeByte(0xd5),
        4 => try writer.writeByte(0xd6),
        8 => try writer.writeByte(0xd7),
        16 => try writer.writeByte(0xd8),
        else => if (data.len <= std.math.maxInt(u8)) {
            try writer.writeAll(&.{ 0xc7, @intCast(data.len) });
        } else if (data.len <= std.math.maxInt(u16)) {
            try writer.writeByte(0xc8);
            try writeBigEndian(writer, @as(u16, @intCast(data.len)));
        } else {
            try writer.writeByte(0xc9);
            try writeBigEndian(writer, std.math.cast(u32, data.len) orelse return error.LengthMismatch);
        },
    }
    try writer.writeByte(@bitCast(kind));
    try writer.writeAll(data);
}

pub fn writeBinHeader(writer: *std.Io.Writer, len: usize) !void {
    switch (len) {
        0...0xff => {
            try writer.writeByte(0xc4);
            try writer.writeByte(@as(u8, @intCast(len)));
        },
        0x0100...0xffff => {
            try writer.writeByte(0xc5);
            try writeBigEndian(writer, @as(u16, @intCast(len)));
        },
        else => {
            try writer.writeByte(0xc6);
            try writeBigEndian(writer, @as(u32, @intCast(std.math.cast(u32, len) orelse return error.LengthMismatch)));
        },
    }
}

pub fn writeArrayHeader(writer: *std.Io.Writer, len: usize) !void {
    switch (len) {
        0...15 => try writer.writeByte(0x90 | @as(u8, @intCast(len))),
        16...0xffff => {
            try writer.writeByte(0xdc);
            try writeBigEndian(writer, @as(u16, @intCast(len)));
        },
        else => {
            try writer.writeByte(0xdd);
            try writeBigEndian(writer, @as(u32, @intCast(std.math.cast(u32, len) orelse return error.LengthMismatch)));
        },
    }
}

pub fn writeMapHeader(writer: *std.Io.Writer, len: usize) !void {
    switch (len) {
        0...15 => try writer.writeByte(0x80 | @as(u8, @intCast(len))),
        16...0xffff => {
            try writer.writeByte(0xde);
            try writeBigEndian(writer, @as(u16, @intCast(len)));
        },
        else => {
            try writer.writeByte(0xdf);
            try writeBigEndian(writer, @as(u32, @intCast(std.math.cast(u32, len) orelse return error.LengthMismatch)));
        },
    }
}

fn writeBigEndian(writer: *std.Io.Writer, value: anytype) !void {
    var buffer: [@sizeOf(@TypeOf(value))]u8 = undefined;
    std.mem.writeInt(@TypeOf(value), &buffer, value, .big);
    try writer.writeAll(&buffer);
}

fn castIntValue(comptime T: type, raw: i128) !T {
    return switch (@typeInfo(T)) {
        .comptime_int => @as(T, std.math.cast(i64, raw) orelse return error.IntegerOverflow),
        .int => std.math.cast(T, raw) orelse error.IntegerOverflow,
        else => error.UnsupportedType,
    };
}

fn encodeFieldName(comptime name: []const u8) [fieldNameEncodedLen(name)]u8 {
    var buffer: [fieldNameEncodedLen(name)]u8 = undefined;
    const header_len = fieldHeaderLen(name.len);

    switch (header_len) {
        1 => buffer[0] = 0xa0 | @as(u8, @intCast(name.len)),
        2 => {
            buffer[0] = 0xd9;
            buffer[1] = @as(u8, @intCast(name.len));
        },
        3 => {
            buffer[0] = 0xda;
            std.mem.writeInt(u16, buffer[1..3], @as(u16, @intCast(name.len)), .big);
        },
        5 => {
            buffer[0] = 0xdb;
            std.mem.writeInt(u32, buffer[1..5], @as(u32, @intCast(name.len)), .big);
        },
        else => unreachable,
    }

    @memcpy(buffer[header_len..], name);
    return buffer;
}

fn fieldHeaderLen(len: usize) comptime_int {
    return switch (len) {
        0...31 => 1,
        32...0xff => 2,
        0x0100...0xffff => 3,
        else => 5,
    };
}

fn fieldNameEncodedLen(comptime name: []const u8) comptime_int {
    return fieldHeaderLen(name.len) + name.len;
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
        .optional => |info| isInlineSequenceElementType(info.child),
        .array => |info| info.child == u8 or isInlineSequenceType(T),
        .pointer => |info| switch (info.size) {
            .slice => info.child == u8 or isInlineSequenceType(T),
            .one => isInlineSequenceElementType(info.child),
            else => false,
        },
        else => false,
    };
}

fn writeInlineSequence(ser: anytype, comptime Sequence: type, value: Sequence) !void {
    const len = switch (@typeInfo(Sequence)) {
        .array => value.len,
        .pointer => value.len,
        else => @compileError("unsupported MessagePack sequence type: " ++ @typeName(Sequence)),
    };

    try writeArrayHeader(ser.writer, len);
    for (value) |item| {
        const written = try ser.writeInlineValue(@TypeOf(item), item);
        if (!written) return error.UnsupportedType;
    }
}

fn effectiveBorrowStrings(cfg: anytype) bool {
    if (comptime meta.hasField(@TypeOf(cfg), "borrow_strings")) return cfg.borrow_strings;
    return false;
}

fn effectiveTrustedText(cfg: anytype) bool {
    if (comptime meta.hasField(@TypeOf(cfg), "trusted_text")) return cfg.trusted_text;
    return false;
}

test "serialize and parse struct to msgpack" {
    const Example = struct {
        firstName: []const u8,
        active: bool,
        kind: enum {
            admin,
            member,
        },
        note: ?[]const u8,
        samples: [3]u16,
        metadata: struct {
            accountId: u64,
        },

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const expected = Example{
        .firstName = "Ada",
        .active = true,
        .kind = .admin,
        .note = null,
        .samples = .{ 3, 5, 8 },
        .metadata = .{
            .accountId = 42,
        },
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serializeWith(&out.writer, expected, .{
        .rename_all = .snake_case,
    }, .{});

    const decoded = try parseSliceWith(Example, std.testing.allocator, out.written(), .{
        .rename_all = .snake_case,
    }, .{});
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualDeep(expected, decoded);
}

test "parseSliceAliased reuses msgpack string bytes from input" {
    const Example = struct {
        message: []const u8,
    };

    const input = [_]u8{
        0x81,
        0xa7,
        'm',
        'e',
        's',
        's',
        'a',
        'g',
        'e',
        0xa2,
        'o',
        'k',
    };

    const decoded = try parseSliceAliased(Example, std.testing.allocator, &input);
    try std.testing.expectEqualStrings("ok", decoded.message);

    const begin = @intFromPtr(input[0..].ptr);
    const end = begin + input.len;
    const ptr = @intFromPtr(decoded.message.ptr);
    try std.testing.expect(ptr >= begin and ptr < end);
}

test "parseSlice keeps msgpack strings owned at the typed edge" {
    const Example = struct {
        message: []const u8,
    };

    const input = [_]u8{
        0x81,
        0xa7,
        'm',
        'e',
        's',
        's',
        'a',
        'g',
        'e',
        0xa2,
        'o',
        'k',
    };

    const decoded = try parseSlice(Example, std.testing.allocator, &input);
    defer typed.free(std.testing.allocator, decoded);
    try std.testing.expectEqualStrings("ok", decoded.message);

    const begin = @intFromPtr(input[0..].ptr);
    const end = begin + input.len;
    const ptr = @intFromPtr(decoded.message.ptr);
    try std.testing.expect(ptr < begin or ptr >= end);
}

test "parse msgpack bin into fixed byte array" {
    const Example = struct {
        payload: [3]u8,
    };

    const input = [_]u8{
        0x81,
        0xa7,
        'p',
        'a',
        'y',
        'l',
        'o',
        'a',
        'd',
        0xc4,
        0x03,
        0x01,
        0x02,
        0x03,
    };

    const decoded = try parseSlice(Example, std.testing.allocator, &input);
    try std.testing.expectEqualDeep([_]u8{ 0x01, 0x02, 0x03 }, decoded.payload);
}

test "reader deserialize reads from fixed msgpack input" {
    const Example = struct {
        name: []const u8,
        count: u16,
    };

    const input = [_]u8{
        0x82,
        0xa4,
        'n',
        'a',
        'm',
        'e',
        0xa3,
        'A',
        'd',
        'a',
        0xa5,
        'c',
        'o',
        'u',
        'n',
        't',
        0x2a,
    };

    var reader = std.Io.Reader.fixed(&input);
    const decoded = try deserialize(Example, std.testing.allocator, &reader);
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualStrings("Ada", decoded.name);
    try std.testing.expectEqual(@as(u16, 42), decoded.count);
}
