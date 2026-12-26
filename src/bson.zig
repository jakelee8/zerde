//! BSON backend for the typed walk.
//!
//! BSON is a document format, so `zerde.bson` is optimized around typed root
//! structs and nested arrays/documents. Scalar roots are intentionally rejected;
//! nested scalar values still flow directly through the generic typed walker.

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

/// A byte string is a kind of its own, apart from text.
const format_form: untagged.Form = .{ .byte_strings = true };
pub const form = format_form;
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

pub const ObjectId = struct {
    bytes: [12]u8,

    pub const zerde_native: typed.NativeFormat = .bson;
};

/// An IEEE 754-2008 128-bit decimal, as its 16 bytes.
pub const Decimal128 = struct {
    bytes: [16]u8,

    pub const zerde_native: typed.NativeFormat = .bson;
};

/// An element of any type: its type byte and its payload, checked as a skipped element is, when read and when written.
pub const Element = struct {
    type: u8,
    data: []const u8,

    pub const zerde_native: typed.NativeFormat = .bson;
};

const object_id_type = 0x07;
const decimal128_type = 0x13;

const ContainerKind = enum {
    object,
    array,
};

pub const ElementSlot = union(enum) {
    root,
    field: []const u8,
    array_index: usize,
};

const Frame = struct {
    kind: ContainerKind,
    start: usize,
    is_root: bool,
};

const ReaderFrame = struct {
    kind: ContainerKind,
    end: usize,
    /// Where a document's keys start in the repeat record.
    keys: usize = 0,
};

/// A document's keys are C strings, compared as bytes.
fn keyOrder(a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
}

/// The element types a typed read maps. A value without a name is the type byte of another element: a read that needs its value
/// refuses it (`mismatch`), and one that skips the member takes any type the specification defines (`skipElement`).
pub const BsonType = enum(u8) {
    double = 0x01,
    string = 0x02,
    document = 0x03,
    array = 0x04,
    binary = 0x05,
    bool = 0x08,
    datetime = 0x09,
    null = 0x0A,
    int32 = 0x10,
    int64 = 0x12,
    _,
};

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) BsonSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return BsonSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !BsonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    errdefer allocator.free(input);
    return BsonDeserializer(@TypeOf(cfg)).initOwned(allocator, input, cfg, try countRoot(cfg));
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !BsonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return BsonDeserializer(@TypeOf(cfg)).initBorrowed(allocator, input, cfg, try countRoot(cfg));
}

/// What is left of `max_items` behind the root document; what a document holds is counted element by element.
fn countRoot(cfg: anytype) error{TooManyItems}!meta.Held(@TypeOf(cfg), "max_items") {
    var left: meta.Held(@TypeOf(cfg), "max_items") = .of(cfg);
    try left.take(1);
    return left;
}

pub fn BsonSerializer(comptime Config: type) type {
    return struct {
        writer: *std.Io.Writer,
        cfg: Config,
        pending_slot: ?ElementSlot = null,
        buffer: std.ArrayListUnmanaged(u8) = .empty,
        stack: [128]Frame = undefined,
        stack_len: usize = 0,

        const Self = @This();
        const allocator = std.heap.page_allocator;

        pub const form = format_form;
        pub const native_format: typed.NativeFormat = .bson;

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn deinit(self: *Self) void {
            _ = self.cfg;
            self.buffer.deinit(allocator);
        }

        pub fn emitNull(self: *Self) !void {
            try self.appendScalar(.null, &.{});
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.appendScalar(.bool, &.{if (value) 0x01 else 0x00});
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            var payload: [8]u8 = undefined;
            const encoded = try encodeInteger(&payload, value);
            try self.appendScalar(encoded.tag, encoded.bytes);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            var payload: [8]u8 = undefined;
            appendLittleEndian(&payload, @as(u64, @bitCast(@as(f64, switch (@typeInfo(@TypeOf(value))) {
                .comptime_float => typed.comptimeF64(value),
                // A wider float would lose digits, or become infinity.
                .float => |info| if (info.bits > 64) return error.UnsupportedType else @as(f64, @floatCast(value)),
                else => return error.UnsupportedType,
            }))));
            try self.appendScalar(.double, &payload);
        }

        /// An `ObjectId`, a `Decimal128` or an `Element`.
        pub fn emitNative(self: *Self, value: anytype) !void {
            if (self.stack_len == 0) return error.BsonRootMustBeDocument;
            const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
            switch (@TypeOf(value)) {
                ObjectId => try appendElementToBuffer(&self.buffer, @fromBackingInt(object_id_type), slot, &value.bytes),
                Decimal128 => try appendElementToBuffer(&self.buffer, @fromBackingInt(decimal128_type), slot, &value.bytes),
                Element => try appendChecked(&self.buffer, value.type, slot, value.data, self.stack_len),
                else => comptime unreachable,
            }
        }

        /// A time as a datetime, which counts milliseconds; a part below one is not rounded away (`Timestamp.floor`).
        pub fn emitTimestamp(self: *Self, value: Timestamp) !void {
            var payload: [8]u8 = undefined;
            appendLittleEndian(&payload, @as(u64, @bitCast(try milliseconds(value))));
            try self.appendScalar(.datetime, &payload);
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            if (self.stack_len == 0) return error.BsonRootMustBeDocument;
            const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
            try appendElementHeader(&self.buffer, .string, slot);
            try appendText(&self.buffer, value, effectiveTrustedText(self.cfg));
        }

        pub fn emitBytes(self: *Self, value: []const u8) !void {
            if (self.stack_len == 0) return error.BsonRootMustBeDocument;
            const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
            try appendElementHeader(&self.buffer, .binary, slot);
            try appendInt32Payload(&self.buffer, value.len);
            try self.buffer.append(allocator, 0x00);
            try self.buffer.appendSlice(allocator, value);
        }

        pub fn emitEnum(self: *Self, comptime _: type, value: anytype) !void {
            try self.emitString(@tagName(value));
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = T;
            const start = if (self.stack_len == 0) blk: {
                try self.buffer.appendNTimes(allocator, 0x00, 4);
                break :blk @as(usize, 0);
            } else blk: {
                const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
                try appendElementHeader(&self.buffer, .document, slot);
                const child_start = self.buffer.items.len;
                try self.buffer.appendNTimes(allocator, 0x00, 4);
                break :blk child_start;
            };
            try self.push(.{
                .kind = .object,
                .start = start,
                .is_root = self.stack_len == 0,
            });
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
            // A key is a C string, so the NUL would end it early.
            if (comptime std.mem.indexOfScalar(u8, name, 0) != null) @compileError("a BSON key cannot hold a NUL byte: " ++ @typeName(Parent));
            comptime meta.requireUtf8Name(Parent, name);
            self.pending_slot = .{ .field = name };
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
            const frame = self.pop();
            if (frame.kind != .object) return error.InvalidBsonState;
            try self.finishFrame(frame);
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            if (self.stack_len == 0) return error.BsonRootMustBeDocument;
            const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
            try appendElementHeader(&self.buffer, .array, slot);
            const start = self.buffer.items.len;
            try self.buffer.appendNTimes(allocator, 0x00, 4);
            try self.push(.{
                .kind = .array,
                .start = start,
                .is_root = false,
            });
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = Child;
            if (self.stack_len == 0 or self.current().kind != .array) return error.InvalidBsonState;
            self.pending_slot = .{ .array_index = index };
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            const frame = self.pop();
            if (frame.kind != .array) return error.InvalidBsonState;
            try self.finishFrame(frame);
        }

        fn appendScalar(self: *Self, tag: BsonType, payload: []const u8) !void {
            if (self.stack_len == 0) return error.BsonRootMustBeDocument;
            const slot = self.takePendingSlot() orelse return error.InvalidBsonState;
            try appendElementToBuffer(&self.buffer, tag, slot, payload);
        }

        fn finishFrame(self: *Self, frame: Frame) !void {
            try self.buffer.append(allocator, 0x00);
            try writeInt32Prefix(self.buffer.items[frame.start .. frame.start + 4], self.buffer.items.len - frame.start);

            if (frame.is_root) {
                try self.writer.writeAll(self.buffer.items);
                self.buffer.clearRetainingCapacity();
            }
        }

        fn takePendingSlot(self: *Self) ?ElementSlot {
            const slot = self.pending_slot;
            self.pending_slot = null;
            return slot;
        }

        fn push(self: *Self, frame: Frame) !void {
            if (self.stack_len == self.stack.len) return error.BsonNestingTooDeep;
            self.stack[self.stack_len] = frame;
            self.stack_len += 1;
        }

        fn pop(self: *Self) Frame {
            self.stack_len -= 1;
            return self.stack[self.stack_len];
        }

        fn current(self: *Self) *Frame {
            return &self.stack[self.stack_len - 1];
        }
    };
}

pub fn BsonDeserializer(comptime Config: type) type {
    return struct {
        pub const form = format_form;
        pub const native_format: typed.NativeFormat = .bson;

        /// Where the key record is allocated: the allocator the deserializer was made with.
        allocator: Allocator,
        input: []const u8,
        cfg: Config,
        index: usize = 0,
        owns_input: bool,
        can_borrow_strings: bool,
        /// The type of the element whose value comes next, not yet checked: a skipped value may be of any type.
        pending_type: ?BsonType = null,
        stack: [meta.max_nesting]ReaderFrame = undefined,
        stack_len: usize = 0,
        /// The keys of the documents open, each checked for a repeat when its document closes.
        repeats: repeat.Record([]const u8, keyOrder) = .{},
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
            if (self.pending_type != null) return error.InvalidBsonState;
            if (self.stack_len != 0) return error.InvalidBsonState;
            if (self.index != self.input.len) return error.TrailingCharacters;
        }

        pub fn borrowStrings(self: *Self) bool {
            return self.can_borrow_strings;
        }

        pub fn errorOffset(self: *Self) usize {
            return self.index;
        }

        pub fn peekKind(self: *Self) !ValueKind {
            // A BSON root is always a document, which has no type byte of its own.
            const tag = self.pending_type orelse return if (self.stack_len == 0 and self.index == 0) .object else error.UnexpectedType;
            return switch (tag) {
                .null => .null,
                .bool => .bool,
                .int32, .int64, .double => .number,
                .string => .string,
                .binary => .bytes,
                .document => .object,
                .array => .array,
                // A datetime has no kind (`atNative`).
                .datetime, _ => error.UnsupportedBsonType,
            };
        }

        /// After `peekKind` said `.number`: whether the element is an integer that fits `T`, which is not taken.
        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {
            const at = self.index;
            const tag = self.pending_type;
            defer {
                self.index = at;
                self.pending_type = tag;
            }
            return switch (try self.readNumber()) {
                .integer => |value| std.math.cast(T, value) != null,
                .float => false,
            };
        }

        /// Whether the next value is an item of BSON's own, which has no kind: an element of a type that the typed walk does not
        /// name, or a binary of a subtype other than 0 and its old form 2, which is more than bytes.
        pub fn atNative(self: *Self) !bool {
            const tag = self.pending_type orelse return false;
            return switch (tag) {
                .double, .string, .document, .array, .bool, .null, .int32, .int64 => false,
                // The subtype stands after the length.
                .binary => self.input.len - self.index > 4 and self.input[self.index + 4] != 0x00 and self.input[self.index + 4] != 0x02,
                .datetime, _ => true,
            };
        }

        /// An `ObjectId`, a `Decimal128` or an `Element`, whose data is the input's own bytes when the read aliases it.
        pub fn readNative(self: *Self, comptime T: type, allocator: Allocator) !T {
            const tag = self.takePendingType() orelse return error.UnexpectedType;
            if (T == Element) {
                const data = try self.takePayload(@backingInt(tag));
                return .{ .type = @backingInt(tag), .data = if (self.can_borrow_strings) data else try allocator.dupe(u8, data) };
            }
            if (@backingInt(tag) != if (T == ObjectId) object_id_type else decimal128_type) return mismatch(tag);
            var out: T = undefined;
            const data = try self.takePayload(@backingInt(tag));
            @memcpy(&out.bytes, data);
            return out;
        }

        /// The next element, which `atNative` named, for a dynamic read: a datetime as a time, any other as it is.
        pub fn readDynamicNative(self: *Self, allocator: Allocator) !value_mod.Value {
            if (self.pending_type == .datetime) return .{ .timestamp = try self.readTimestamp(allocator) };
            const tag = self.takePendingType() orelse return error.UnexpectedType;
            const data = try self.takePayload(@backingInt(tag));
            return .{ .native = .{ .bson = .{ .type = @backingInt(tag), .data = .{ .bytes = try allocator.dupe(u8, data), .allocated = true } } } };
        }

        /// The payload of an element of type `tag`, checked as a skipped one is.
        fn takePayload(self: *Self, tag: u8) ![]const u8 {
            const start = self.index;
            try self.skipElement(tag, self.stack_len);
            return self.input[start..self.index];
        }

        /// A time: a datetime, or a text.
        pub fn readTimestamp(self: *Self, allocator: Allocator) !Timestamp {
            if (self.pending_type == .string) return typed.readTimestampText(allocator, self);
            try self.expectType(.datetime);
            return .{ .nanoseconds = @as(i96, try self.readInt64()) * std.time.ns_per_ms };
        }

        pub fn readNull(self: *Self) !void {
            try self.expectType(.null);
        }

        pub fn readBool(self: *Self) !bool {
            try self.expectType(.bool);
            return switch (try self.readByte()) {
                0x00 => false,
                0x01 => true,
                else => error.InvalidBooleanValue,
            };
        }

        pub fn readNumber(self: *Self) !Number {
            const tag = self.takePendingType() orelse return error.UnexpectedType;
            return switch (tag) {
                .int32 => .{ .integer = try self.readInt32() },
                .int64 => .{ .integer = try self.readInt64() },
                .double => .{ .float = try self.readF64() },
                else => mismatch(tag),
            };
        }

        /// An integer field takes an int32, an int64, and a double that holds a whole number at most 2^53 from zero: JavaScript
        /// sends a number beyond 32 bits only as a double.
        pub fn readInt(self: *Self, comptime T: type) !T {
            var number = try self.readNumber();
            if (number == .float) {
                const value = number.float;
                if (@trunc(value) != value or @abs(value) > 0x1p53) return error.UnexpectedType;
                number = .{ .integer = @intFromFloat(value) };
            }
            return typed.decodeIntNumber(T, number);
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            _ = allocator;
            try self.expectType(.string);
            return .{
                .bytes = try self.readStringBytes(),
                .allocated = false,
            };
        }

        pub fn readBytes(self: *Self, allocator: Allocator) !StringToken {
            _ = allocator;
            try self.expectType(.binary);
            return .{
                .bytes = try self.readBinaryBytes(),
                .allocated = false,
            };
        }

        /// The head of a byte field (`typed.ByteItem`): a binary, an array of integers or null.
        pub inline fn readByteItem(self: *Self, allocator: Allocator, comptime max: usize) !typed.ByteItem {
            _ = allocator;
            _ = max;
            const tag = self.takePendingType() orelse return error.UnexpectedType;
            switch (tag) {
                .binary => return .{ .bytes = .{ .bytes = try self.readBinaryBytes(), .allocated = false } },
                .array => {
                    try self.openArray();
                    return .{ .list = null };
                },
                .null => return .none,
                else => return mismatch(tag),
            }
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

        /// The start of an array, or a null in its place (`typed.ListStart`).
        pub fn beginList(self: *Self) !typed.ListStart {
            if (self.takePendingType()) |tag| {
                if (tag != .array) {
                    if (tag != .null) return mismatch(tag);
                    return .none;
                }
            } else if (self.stack_len == 0) {
                return error.BsonRootMustBeDocument;
            } else {
                return error.UnexpectedType;
            }

            try self.openArray();
            return .{ .items = null };
        }

        fn openArray(self: *Self) !void {
            try self.push(.{
                .kind = .array,
                .end = try self.readDocumentEnd(),
            });
        }

        pub fn nextArrayItem(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .array) return error.InvalidBsonState;

            if (self.index == frame.end - 1) {
                if (self.input[self.index] != 0x00) return error.InvalidDocumentTerminator;
                self.index += 1;
                _ = self.pop();
                return false;
            }

            try self.items_left.take(1);
            const tag: BsonType = @fromBackingInt(try self.readByte());
            _ = try self.readCString();
            self.pending_type = tag;
            return true;
        }

        pub fn beginObject(self: *Self) !void {
            if (!try self.beginMap()) return error.UnexpectedType;
        }

        /// The start of a document: false for a null in its place (`typed.ListStart`).
        pub fn beginMap(self: *Self) !bool {
            if (self.takePendingType()) |tag| {
                if (tag != .document) {
                    if (tag != .null) return mismatch(tag);
                    return false;
                }
            }

            try self.push(.{
                .kind = .object,
                .end = try self.readDocumentEnd(),
                .keys = self.repeats.mark(),
            });
            return true;
        }

        /// The next key of the document being read, recorded for the repeat check when the document closes.
        pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {
            const token = (try self.nextSortedKey(allocator)) orelse return null;
            try self.repeats.add(self.allocator, token.bytes);
            return token;
        }

        /// The next key of a `SortedMap`, not recorded: the sorted map checks its own keys.
        pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {
            _ = allocator;
            if (!try self.startKey()) return null;
            const key = try self.readKey();
            try self.checkText(key);
            return .{ .bytes = key, .allocated = false };
        }

        /// The next key of a struct's document, matched to one of `T`'s fields; one that names no field is `.unknown`.
        pub fn nextObjectFieldIndex(self: *Self, comptime T: type, comptime cfg: anytype) !typed.ObjectFieldLookup {
            if (!try self.startKey()) return .end;
            const key = try self.readKey();
            // A key that names a field is UTF-8, as the name is.
            typed.requireUtf8FieldNames(T, cfg);
            if (typed.matchStructFieldIndex(T, cfg, key)) |index| return .{ .field_index = index };
            try self.checkText(key);
            // With unknown members denied and no extras the typed layer fails at once, so a record would only cost memory.
            if (comptime !(meta.effectiveDenyUnknownFields(T, cfg) and meta.extrasField(T) == null)) {
                try self.repeats.add(self.allocator, key);
            }
            return .unknown;
        }

        /// Reads the type byte and the key of the next element, and keeps the type for its value.
        fn readKey(self: *Self) ![]const u8 {
            const tag: BsonType = @fromBackingInt(try self.readByte());
            const key = try self.readCString();
            try self.checkStringLen(key.len);
            self.pending_type = tag;
            return key;
        }

        /// Whether the document being read has another element: false at its terminator, with the document closed.
        fn startKey(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .object) return error.InvalidBsonState;
            if (self.index == frame.end - 1) {
                if (self.input[self.index] != 0x00) return error.InvalidDocumentTerminator;
                self.index += 1;
                try self.repeats.close(frame.keys);
                _ = self.pop();
                return false;
            }
            // The key and its value.
            try self.items_left.take(2);
            return true;
        }

        pub fn skipValue(self: *Self, allocator: Allocator) !void {
            _ = allocator;
            const tag = self.pending_type orelse return error.InvalidBsonState;
            self.pending_type = null;
            try self.skipElement(@backingInt(tag), self.stack_len);
        }

        fn takePendingType(self: *Self) ?BsonType {
            const tag = self.pending_type;
            self.pending_type = null;
            return tag;
        }

        fn expectType(self: *Self, comptime expected: BsonType) !void {
            const tag = self.takePendingType() orelse return error.UnexpectedType;
            if (tag != expected) return mismatch(tag);
        }

        /// The error of a type that a read did not expect.
        fn mismatch(tag: BsonType) error{ UnexpectedType, UnsupportedBsonType } {
            return if (std.enums.tagName(BsonType, tag) == null) error.UnsupportedBsonType else error.UnexpectedType;
        }

        fn readDocumentEnd(self: *Self) !usize {
            const start = self.index;
            const len = try self.readInt32();
            if (len < 5) return error.InvalidDocumentLength;
            // Compared before the sum, which could pass the end of a 32-bit `usize`.
            if (@as(usize, @intCast(len)) > self.input.len - start) return error.UnexpectedEndOfInput;
            return start + @as(usize, @intCast(len));
        }

        fn readStringBytes(self: *Self) ![]const u8 {
            const len = try self.readInt32();
            if (len <= 0) return error.InvalidStringLength;
            const usize_len = @as(usize, @intCast(len));
            if (self.input.len - self.index < usize_len) return error.UnexpectedEndOfInput;
            const end = self.index + usize_len;
            if (self.input[end - 1] != 0x00) return error.InvalidStringTerminator;
            const bytes = self.input[self.index .. end - 1];
            try self.checkStringLen(bytes.len);
            try self.checkText(bytes);
            self.index = end;
            return bytes;
        }

        fn readBinaryBytes(self: *Self) ![]const u8 {
            const len = try self.readInt32();
            if (len < 0) return error.InvalidBinaryLength;
            const usize_len = @as(usize, @intCast(len));
            const subtype = try self.readByte();
            if (self.input.len - self.index < usize_len) return error.UnexpectedEndOfInput;
            const bytes = self.input[self.index .. self.index + usize_len];
            self.index += usize_len;
            // The old binary subtype states the length of the data again, before it.
            if (subtype == 0x02) {
                if (bytes.len < 4 or std.mem.readInt(i32, bytes[0..4], .little) != bytes.len - 4) return error.InvalidBinaryLength;
                try self.checkStringLen(bytes.len - 4);
                return bytes[4..];
            }
            try self.checkStringLen(bytes.len);
            return bytes;
        }

        fn checkText(self: *Self, text: []const u8) !void {
            if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(text)) return error.InvalidUtf8;
        }

        fn readCString(self: *Self) ![]const u8 {
            const start = self.index;
            while (self.index < self.input.len and self.input[self.index] != 0x00) : (self.index += 1) {}
            if (self.index >= self.input.len) return error.UnexpectedEndOfInput;
            const bytes = self.input[start..self.index];
            self.index += 1;
            return bytes;
        }

        fn readByte(self: *Self) !u8 {
            if (self.index >= self.input.len) return error.UnexpectedEndOfInput;
            const value = self.input[self.index];
            self.index += 1;
            return value;
        }

        fn readInt32(self: *Self) !i32 {
            const raw = try self.readLittle(u32);
            return @bitCast(raw);
        }

        fn readInt64(self: *Self) !i64 {
            const raw = try self.readLittle(u64);
            return @bitCast(raw);
        }

        fn readF64(self: *Self) !f64 {
            return @bitCast(try self.readLittle(u64));
        }

        fn readLittle(self: *Self, comptime T: type) !T {
            if (self.input.len - self.index < @sizeOf(T)) return error.UnexpectedEndOfInput;
            var value: T = 0;
            inline for (0..@sizeOf(T)) |offset| {
                value |= @as(T, self.input[self.index + offset]) << @as(std.math.Log2Int(T), @intCast(offset * 8));
            }
            self.index += @sizeOf(T);
            return value;
        }

        /// Steps over the payload of an element of type `tag`, any BSON type, with `depth` containers open around it. A
        /// document or array is walked element by element within its length, and a document that names a key twice is
        /// refused, at any depth.
        fn skipElement(self: *Self, tag: u8, depth: usize) !void {
            switch (tag) {
                // undefined, null, min key, max key
                0x06, 0x0A, 0xFF, 0x7F => {},
                0x08 => if (try self.readByte() > 0x01) return error.InvalidBooleanValue,
                0x10 => _ = try self.readLittle(u32),
                // double, UTC datetime, timestamp, int64
                0x01, 0x09, 0x11, 0x12 => _ = try self.readLittle(u64),
                // ObjectId, decimal128
                0x07 => try self.skipBytes(12),
                0x13 => try self.skipBytes(16),
                // string, JavaScript code, symbol
                0x02, 0x0D, 0x0E => _ = try self.readStringBytes(),
                0x05 => _ = try self.readBinaryBytes(),
                // regular expression: its pattern and its options
                0x0B => for (0..2) |_| {
                    const text = try self.readCString();
                    try self.checkStringLen(text.len);
                    try self.checkText(text);
                },
                // DBPointer: a namespace and an ObjectId
                0x0C => {
                    _ = try self.readStringBytes();
                    try self.skipBytes(12);
                },
                // JavaScript code with scope: a length that counts itself, the code, and the scope document
                0x0F => {
                    const end = try self.readDocumentEnd();
                    _ = try self.readStringBytes();
                    try self.skipElement(0x03, depth);
                    if (self.index != end) return error.InvalidDocumentLength;
                },
                0x03, 0x04 => {
                    if (depth >= self.max_depth.get()) return error.BsonNestingTooDeep;
                    const document = tag == 0x03;
                    const end = try self.readDocumentEnd();
                    const first = self.repeats.mark();
                    while (self.index < end - 1) {
                        try self.items_left.take(1);
                        const element = try self.readByte();
                        const key = try self.readCString();
                        // An array's keys are its indices.
                        if (document) {
                            try self.items_left.take(1);
                            try self.checkStringLen(key.len);
                            try self.checkText(key);
                            try self.repeats.add(self.allocator, key);
                        }
                        try self.skipElement(element, depth + 1);
                    }
                    if (self.index + 1 != end or self.input[self.index] != 0x00) return error.InvalidDocumentTerminator;
                    self.index += 1;
                    if (document) try self.repeats.close(first);
                },
                else => return error.UnsupportedBsonType,
            }
        }

        fn skipBytes(self: *Self, len: usize) !void {
            if (self.input.len - self.index < len) return error.UnexpectedEndOfInput;
            self.index += len;
        }

        fn push(self: *Self, frame: ReaderFrame) !void {
            // The length rises by one, so it meets every bound, and a parse runs fewer instructions than with `>=`.
            if (self.stack_len == self.max_depth.get()) return error.BsonNestingTooDeep;
            self.stack[self.stack_len] = frame;
            self.stack_len += 1;
        }

        fn pop(self: *Self) ReaderFrame {
            self.stack_len -= 1;
            return self.stack[self.stack_len];
        }

        fn current(self: *Self) *ReaderFrame {
            return &self.stack[self.stack_len - 1];
        }
    };
}

/// Appends the element of type `kind` whose payload is `data`, refused unless `data` is one payload of that type, as a
/// skipped element is checked (`error.InvalidNative`). `depth` containers are open around it.
pub fn appendChecked(buffer: *std.ArrayListUnmanaged(u8), kind: u8, slot: ElementSlot, data: []const u8, depth: usize) !void {
    var check = BsonDeserializer(@TypeOf(.{})).initBorrowed(std.heap.page_allocator, data, .{}, .{ .value = {} });
    defer check.deinit(std.heap.page_allocator);
    check.skipElement(kind, depth) catch |err| return switch (err) {
        error.OutOfMemory, error.BsonNestingTooDeep => err,
        else => error.InvalidNative,
    };
    if (check.index != data.len) return error.InvalidNative;
    try appendElementToBuffer(buffer, @fromBackingInt(kind), slot, data);
}

/// The milliseconds of a datetime.
pub fn milliseconds(value: Timestamp) error{ InexactTimestamp, TimestampOutOfRange }!i64 {
    if (@mod(value.nanoseconds, std.time.ns_per_ms) != 0) return error.InexactTimestamp;
    return std.math.cast(i64, @divExact(value.nanoseconds, std.time.ns_per_ms)) orelse error.TimestampOutOfRange;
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

fn appendElementToBuffer(buffer: *std.ArrayListUnmanaged(u8), tag: BsonType, slot: ElementSlot, payload: []const u8) !void {
    try appendElementHeader(buffer, tag, slot);
    try buffer.appendSlice(BsonSerializer(WriteConfig).allocator, payload);
}

pub fn appendElementHeader(buffer: *std.ArrayListUnmanaged(u8), tag: BsonType, slot: ElementSlot) !void {
    try buffer.append(BsonSerializer(WriteConfig).allocator, @backingInt(tag));
    try appendSlotName(buffer, slot);
}

fn appendSlotName(buffer: *std.ArrayListUnmanaged(u8), slot: ElementSlot) !void {
    switch (slot) {
        .root => return error.InvalidBsonState,
        .field => |name| {
            try buffer.appendSlice(BsonSerializer(WriteConfig).allocator, name);
            try buffer.append(BsonSerializer(WriteConfig).allocator, 0x00);
        },
        .array_index => |index| {
            var scratch: [32]u8 = undefined;
            const key = try std.fmt.bufPrint(&scratch, "{d}", .{index});
            try buffer.appendSlice(BsonSerializer(WriteConfig).allocator, key);
            try buffer.append(BsonSerializer(WriteConfig).allocator, 0x00);
        },
    }
}

/// Appends the payload of a string element, refused unless it is UTF-8 or `trusted`. `buffer`, as for `appendElementHeader`
/// and `appendInt32Payload`, is allocated with `std.heap.page_allocator`.
pub fn appendText(buffer: *std.ArrayListUnmanaged(u8), value: []const u8, trusted: bool) !void {
    if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;
    try appendInt32Payload(buffer, value.len + 1);
    try buffer.appendSlice(BsonSerializer(WriteConfig).allocator, value);
    try buffer.append(BsonSerializer(WriteConfig).allocator, 0x00);
}

pub fn appendInt32Payload(buffer: *std.ArrayListUnmanaged(u8), value: usize) !void {
    const len = std.math.cast(i32, value) orelse return error.LengthMismatch;
    var bytes: [4]u8 = undefined;
    try writeInt32Prefix(&bytes, @as(usize, @intCast(len)));
    try buffer.appendSlice(BsonSerializer(WriteConfig).allocator, &bytes);
}

pub fn writeInt32Prefix(dst: []u8, value: usize) !void {
    const len = std.math.cast(i32, value) orelse return error.LengthMismatch;
    appendLittleEndian(dst, @as(u32, @bitCast(len)));
}

pub fn encodeInteger(buffer: *[8]u8, value: anytype) !struct { tag: BsonType, bytes: []const u8 } {
    switch (@typeInfo(@TypeOf(value))) {
        .comptime_int => {
            if (std.math.cast(i32, value)) |narrow| {
                appendLittleEndian(buffer[0..4], @as(u32, @bitCast(narrow)));
                return .{ .tag = .int32, .bytes = buffer[0..4] };
            }
            if (std.math.cast(i64, value)) |wide| {
                appendLittleEndian(buffer, @as(u64, @bitCast(wide)));
                return .{ .tag = .int64, .bytes = buffer[0..8] };
            }
            return error.BsonIntegerOutOfRange;
        },
        .int => |info| {
            if (info.signedness == .unsigned) {
                const unsigned = std.math.cast(u64, value) orelse return error.BsonIntegerOutOfRange;
                if (unsigned <= std.math.maxInt(i32)) {
                    appendLittleEndian(buffer[0..4], @as(u32, @bitCast(@as(i32, @intCast(unsigned)))));
                    return .{ .tag = .int32, .bytes = buffer[0..4] };
                }
                if (unsigned <= std.math.maxInt(i64)) {
                    appendLittleEndian(buffer, @as(u64, @bitCast(@as(i64, @intCast(unsigned)))));
                    return .{ .tag = .int64, .bytes = buffer[0..8] };
                }
                return error.BsonIntegerOutOfRange;
            }

            const signed = std.math.cast(i64, value) orelse return error.BsonIntegerOutOfRange;
            if (std.math.cast(i32, signed)) |narrow| {
                appendLittleEndian(buffer[0..4], @as(u32, @bitCast(narrow)));
                return .{ .tag = .int32, .bytes = buffer[0..4] };
            }
            appendLittleEndian(buffer, @as(u64, @bitCast(signed)));
            return .{ .tag = .int64, .bytes = buffer[0..8] };
        },
        else => return error.UnsupportedType,
    }
}

fn appendLittleEndian(bytes: []u8, value: anytype) void {
    const Int = @TypeOf(value);
    for (0..bytes.len) |offset| {
        bytes[offset] = @as(u8, @truncate(value >> @as(std.math.Log2Int(Int), @intCast(offset * 8))));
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

test "serialize and parse struct to bson" {
    const Example = struct {
        firstName: []const u8,
        active: bool,
        kind: enum {
            captain,
            doctor,
        },
        note: ?[]const u8,
        samples: [3]u16,
        payload: [4]u8,
        metadata: struct {
            bounty: u64,
        },

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const expected = Example{
        .firstName = "Chopper",
        .active = true,
        .kind = .doctor,
        .note = null,
        .samples = .{ 3, 5, 8 },
        .payload = .{ 0xaa, 0xbb, 0xcc, 0xdd },
        .metadata = .{
            .bounty = 1_000,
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

test "parseSliceAliased reuses bson string bytes from input" {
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

test "parse bson binary into fixed byte array" {
    const Example = struct {
        payload: [3]u8,
    };

    const input = [_]u8{
        0x16, 0x00, 0x00, 0x00,
        0x05, 'p',  'a',  'y',
        'l',  'o',  'a',  'd',
        0x00, 0x03, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x02,
        0x03, 0x00,
    };

    const decoded = try parseSlice(Example, std.testing.allocator, &input);
    try std.testing.expectEqualDeep([_]u8{ 0x01, 0x02, 0x03 }, decoded.payload);
}

test "reader deserialize reads from a fixed BSON input" {
    const Example = struct {
        name: []const u8,
        count: u16,
    };

    const input = [_]u8{
        0x1e, 0x00, 0x00, 0x00,
        0x02, 'n',  'a',  'm',
        'e',  0x00, 0x04, 0x00,
        0x00, 0x00, 'A',  'd',
        'a',  0x00, 0x10, 'c',
        'o',  'u',  'n',  't',
        0x00, 0x2a, 0x00, 0x00,
        0x00, 0x00,
    };

    var reader = std.Io.Reader.fixed(&input);
    const decoded = try deserialize(Example, std.testing.allocator, &reader);
    defer typed.free(std.testing.allocator, decoded);

    try std.testing.expectEqualStrings("Ada", decoded.name);
    try std.testing.expectEqual(@as(u16, 42), decoded.count);
}
