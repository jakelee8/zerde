//! JSON backend for the typed walk.
//!
//! The typed layer decides what Zig type is being read or written. This file
//! only implements JSON syntax, tokenization, and container state management.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const diagnostic_mod = @import("diagnostic.zig");
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const bulk = @import("bulk.zig");
const sizing = @import("sizing.zig");
const number_text = @import("number_text.zig");
const float_text = @import("float_text.zig");
const repeat = @import("repeat.zig");
const untagged = @import("untagged.zig");
const Number = typed.Number;
const StringToken = typed.StringToken;
const ValueKind = typed.ValueKind;
const BytesEncoding = meta.BytesEncoding;

/// JSON has no byte type, so the serde option `bytes` says how bytes are written and read. A reader in another language may
/// hold a number as a binary64, so the serde option `int_text` carries an integer as a string.
const format_form: untagged.Form = .{ .bytes_choice = true, .int_text_choice = true };
pub const form = format_form;

pub const FieldCase = meta.FieldCase;

/// One JSON value kept as its text; see `typed.RawOf`.
pub const Raw = typed.RawOf(.json);

/// Reader-side limits and aliasing policy.
pub const ReadConfig = struct {
    limits: meta.Limits = .{},
    borrow_strings: bool = false,
    /// Do not check that text is UTF-8 (`error.InvalidUtf8`): for an item known to be valid already,
    /// such as one this library wrote and a store authenticated, where checking again costs more than
    /// the rest of the read. Input that has not been checked once must not be read this way.
    trusted_text: bool = false,
};
pub const WriteConfig = struct {
    /// Do not check that text is UTF-8 on the way out (`error.InvalidUtf8`): for text known to be
    /// valid already, such as a string just read from a source that was checked.
    trusted_text: bool = false,
    /// For `valueWriter`: the order of each map's keys (`KeyOrder`).
    key_order: KeyOrder = .written,
    /// Write RFC 8785 (JSON Canonicalization Scheme) text: keys in UTF-16 order, numbers as ECMAScript writes them and only when
    /// that text carries the exact value (`error.InexactNumber`). A typed write streams, so it takes no allocator and refuses
    /// what needs memory (a `SortedMap`) or is not canonical already (a `Raw` or extras item, `error.NonCanonicalJson`);
    /// `serializeCanonical` has an allocator and does both. A `valueWriter` with it sorts by UTF-16 order whatever `key_order` says
    /// and canonicalizes a `writeRaw` text.
    canonical: bool = false,
};
pub const ParseError = anyerror;

/// The order of the keys of a map that a `valueWriter` writes. A repeated key is `error.DuplicateField` in both.
pub const KeyOrder = enum {
    /// The order the keys are given in.
    written,
    /// The order of deterministic CBOR: shorter keys first, equal lengths bytewise. It is not lexicographic.
    cbor,
};

const ContainerKind = enum {
    object,
    array,
};

const Container = struct {
    kind: ContainerKind,
    first: bool,
};

/// A container the deserializer has open; an object's `keys` is where its keys start in the repeat record.
const ReadContainer = struct {
    kind: ContainerKind,
    first: bool,
    keys: usize = 0,
};

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) JsonSerializer(@TypeOf(cfg), configMode(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return JsonSerializer(@TypeOf(cfg), configMode(cfg)).init(writer, cfg);
}

/// How a typed write goes: as plain JSON, as canonical JSON that streams, or as canonical JSON that may use memory (`serializeCanonical`).
pub const SerializerMode = enum { plain, canonical, canonical_buffered };

fn configMode(comptime cfg: anytype) SerializerMode {
    return if (readLimitFlag(cfg, "canonical", false)) .canonical else .plain;
}

/// The field order of a write with `cfg`: `utf16`, and required, when it is canonical.
pub fn fieldOrderPolicy(comptime cfg: anytype) meta.FieldOrderPolicy {
    if (readLimitFlag(cfg, "canonical", false)) return .{ .default = .utf16, .required = true };
    return .{};
}

/// Reader-backed deserializer. The reader payload is copied and owned by the backend.
pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !JsonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    var deserializer = JsonDeserializer(@TypeOf(cfg)).initOwned(allocator, input, cfg);
    deserializer.skipByteOrderMark();
    return deserializer;
}

/// Slice-backed deserializer. The raw bytes are borrowed from the caller.
pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !JsonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    var deserializer = JsonDeserializer(@TypeOf(cfg)).initBorrowed(allocator, input, cfg);
    deserializer.skipByteOrderMark();
    return deserializer;
}

/// Streaming JSON writer used by the typed layer. `mode` is `.plain`, `.canonical` (RFC 8785, streams, no allocator) or
/// `.canonical_buffered` (`serializeCanonical`: the same, with an allocator for what it must sort or canonicalize).
pub fn JsonSerializer(comptime Config: type, comptime mode: SerializerMode) type {
    return struct {
        writer: *std.Io.Writer,
        cfg: Config,
        stack: [128]Container = undefined,
        stack_len: usize = 0,
        /// Only a `.canonical_buffered` write has them: the allocator, the items it canonicalized (kept until `deinit`, since a
        /// cursor may still read one), and the writer an encode hook writes through.
        allocator: if (buffered) Allocator else void = undefined,
        scratch: if (buffered) std.ArrayList([]u8) else void = if (buffered) .empty else {},
        values: if (buffered) ValueWriter(null) else void = undefined,
        values_open: if (buffered) bool else void = if (buffered) false else {},

        const Self = @This();
        const canonical = mode != .plain;
        const buffered = mode == .canonical_buffered;

        pub const form = format_form;

        /// How the typed layer writes a `SortedMap`: as it is stored, not at all (it needs memory to sort), or sorted through an index.
        pub const sorted_maps: typed.SortedMaps = switch (mode) {
            .plain => .stored,
            .canonical => .refused,
            .canonical_buffered => .indexed,
        };

        /// Releases what a `.canonical_buffered` write holds.
        pub fn deinit(self: *Self) void {
            if (comptime !buffered) return;
            if (self.values_open) self.values.deinit();
            for (self.scratch.items) |item| self.allocator.free(item);
            self.scratch.deinit(self.allocator);
        }

        /// The order of `entries`, `SortedMap` entries, by `meta.utf16Order` of their keys: indexes the caller frees with `freeSortedOrder`.
        pub fn sortedOrder(self: *Self, entries: anytype) ![]usize {
            const order = try self.allocator.alloc(usize, entries.len);
            errdefer self.allocator.free(order);
            for (order, 0..) |*slot, index| slot.* = index;
            const Order = struct {
                entries: @TypeOf(entries),
                fn less(ctx: @This(), a: usize, b: usize) bool {
                    return meta.utf16Order(ctx.entries[a].key, ctx.entries[b].key) == .lt;
                }
            };
            std.sort.pdq(usize, order, Order{ .entries = entries }, Order.less);
            for (order[@min(1, order.len)..], 0..) |at, before| {
                if (std.mem.eql(u8, entries[order[before]].key, entries[at].key)) return error.DuplicateField;
            }
            return order;
        }

        pub fn freeSortedOrder(self: *Self, order: []usize) void {
            self.allocator.free(order);
        }

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .writer = writer,
                .cfg = cfg,
            };
        }

        pub fn emitNull(self: *Self) !void {
            _ = self.cfg;
            try self.writer.writeAll("null");
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            if (value) {
                try self.writer.writeAll("true");
            } else {
                try self.writer.writeAll("false");
            }
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            if (comptime canonical) return writeCanonicalInteger(self.writer, value);
            try self.writer.print("{}", .{value});
        }

        /// An integer under the serde option `int_text`: a string of its digits, which is canonical for every value.
        pub fn emitIntegerText(self: *Self, value: anytype) !void {
            try self.writer.print("\"{}\"", .{value});
        }

        /// JSON has no NaN or infinity (RFC 8259 §6), so a float that is neither finite is
        /// refused instead of written as `nan` or `inf`, which no JSON parser accepts.
        pub fn emitFloat(self: *Self, value: anytype) !void {
            var buffer: [float_text_max]u8 = undefined;
            if (comptime canonical) return self.writer.writeAll(try canonicalFloatText(&buffer, value));
            const held = if (@TypeOf(value) == comptime_float) typed.comptimeF64(value) else value;
            if (!std.math.isFinite(held)) return error.NonFiniteFloat;
            try self.writer.writeAll(floatText(&buffer, held));
        }

        /// `emitFloat` for the float payload of an untagged union (`untagged.zig`): the text of a whole number gets `.0`
        /// (`2` is `2.0`, `-0` is `-0.0`), so that it reads back as a float token and not as an integer one (`floatTextPointed`).
        pub fn emitFloatAsFloat(self: *Self, value: anytype) !void {
            // JCS cannot keep `2` and `2.0` apart, so a canonical write puts out what `emitFloat` does.
            if (comptime canonical) return self.emitFloat(value);
            if (!std.math.isFinite(value)) return error.NonFiniteFloat;
            var buffer: [float_text_pointed_max]u8 = undefined;
            try self.writer.writeAll(floatTextPointed(&buffer, value));
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            try writeStringText(self.writer, value, readLimitFlag(self.cfg, "trusted_text", false));
        }

        pub fn emitEnum(self: *Self, comptime E: type, value: E) !void {
            if (comptime @typeInfo(E).@"enum".mode == .nonexhaustive) {
                try writeEscapedString(self.writer, @tagName(value));
            } else switch (value) {
                inline else => |tag| try self.writer.writeAll(comptime quotedName(@tagName(tag))),
            }
        }

        pub const ExtrasCursor = ExtrasText;

        /// Starts walking an extras object: JSON text as a read leaves it, `{"key":value,...}`. A canonical write requires it to be
        /// canonical already (`error.NonCanonicalJson`), so that its members come in order; `serializeCanonical` canonicalizes it.
        pub fn beginExtras(self: *Self, bytes: []const u8) !ExtrasCursor {
            if (bytes.len == 0) return .{ .bytes = bytes, .pos = 0 };
            var text = bytes;
            // The members of an extras object join the struct that is open, so the object adds no container of its own.
            const outer = self.stack_len - 1;
            if (comptime buffered) {
                const owned = try canonicalizeItem(self.allocator, bytes, outer);
                errdefer self.allocator.free(owned);
                try self.scratch.append(self.allocator, owned);
                text = owned;
            } else if (comptime canonical) {
                try verifyCanonicalAt(bytes, outer);
            } else {
                try verifyText(bytes, outer);
            }
            return openExtras(text);
        }

        /// Writes the member and moves the cursor past it.
        fn takeExtra(self: *Self, cursor: *ExtrasCursor, member: ExtraMember) !void {
            try self.separate(.object);
            try self.writer.writeAll(member.key);
            try self.writer.writeByte(':');
            try self.writer.writeAll(member.value);
            cursor.pos = member.next;
        }

        /// Writes the extras members whose key sorts before `name`, the wire name of the next declared member, by UTF-16 order, so
        /// that the whole object stays in key order, and stops at the first that sorts after it. A member with that very key
        /// repeats the declared one.
        pub fn emitExtrasBeforeName(self: *Self, cursor: *ExtrasCursor, comptime name: []const u8) !void {
            while (try peekExtra(cursor)) |member| {
                switch (utf16KeyOrderName(member.key, name)) {
                    .lt => {},
                    .eq => return error.DuplicateField,
                    .gt => return,
                }
                try self.takeExtra(cursor, member);
            }
        }

        /// Writes the members of an extras object after the declared ones, each as it is. None may
        /// repeat a declared member.
        pub fn finishExtras(self: *Self, cursor: *ExtrasCursor, comptime declared: []const meta.FieldKey) !void {
            while (try peekExtra(cursor)) |member| {
                try refuseDeclared(member.key, declared);
                try self.takeExtra(cursor, member);
            }
        }

        /// A streaming writer for a wire type's encode hook; see `Encoder`. In a `.canonical_buffered` write it writes through a
        /// canonical `ValueWriter`, so its keys may come in any order.
        pub fn encoder(self: *Self, comptime choice: ?BytesEncoding) Encoder(choice) {
            var result: Encoder(choice) = .{ .writer = self.writer, .trusted_text = readLimitFlag(self.cfg, "trusted_text", false), .canonical = canonical, .outer = self.stack_len };
            if (comptime buffered) {
                if (self.values_open) self.values.deinit();
                self.values = ValueWriter(null).init(self.allocator, self.writer);
                self.values.trusted_text = result.trusted_text;
                self.values.canonical = true;
                self.values.outer = self.stack_len;
                self.values_open = true;
                result.buffered = &self.values;
            }
            return result;
        }

        pub const raw_format: typed.RawFormat = .json;

        /// Writes JSON text that was read as `json.Raw`, after checking it is one JSON value that nests no deeper than 128 with the
        /// containers around it. A canonical write requires the text to be canonical (`error.NonCanonicalJson`);
        /// `serializeCanonical` canonicalizes it.
        pub fn emitRaw(self: *Self, value: []const u8) !void {
            if (comptime buffered) {
                const text = try canonicalizeItem(self.allocator, value, self.stack_len);
                defer self.allocator.free(text);
                try self.writer.writeAll(text);
                return;
            }
            if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);
            try self.writer.writeAll(value);
        }

        pub fn emitBytes(self: *Self, value: []const u8, comptime choice: ?BytesEncoding) !void {
            // A list is a container, which counts for the nesting limit.
            if (comptime choice.? == .list) if (self.stack_len == self.stack.len) return error.JsonNestingTooDeep;
            try writeBytesText(self.writer, choice.?, value);
        }

        /// `emitString` in pieces, for a resumable write (see `typed.serializeResumable`).
        pub fn emitStringPart(self: *Self, value: []const u8, state: *typed.TextState) !void {
            try writeEscapedPart(self.writer, value, state, readLimitFlag(self.cfg, "trusted_text", false));
        }

        /// `emitBytes` in pieces.
        pub fn emitBytesPart(self: *Self, value: []const u8, state: *typed.TextState, comptime choice: ?BytesEncoding) !void {
            if (comptime choice.? == .list) if (self.stack_len == self.stack.len) return error.JsonNestingTooDeep;
            try writeBytesPart(self.writer, choice.?, value, state, false);
        }

        /// `emitRaw` in pieces: the text is checked once, before the first byte.
        pub fn emitRawPart(self: *Self, value: []const u8, state: *typed.TextState) !void {
            if (!state.started) {
                if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);
                state.started = true;
            }
            try typed.copyPart(self.writer, value, &state.at);
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            _ = T;
            try self.writer.writeByte('{');
            try self.push(.{ .kind = .object, .first = true });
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
            _ = Parent;
            _ = FieldType;
            try self.separate(.object);
            try self.writer.writeAll(comptime quotedName(name) ++ ":");
            return true;
        }

        /// The start of an entry of a map whose keys are data (`SortedMap`) and the end of its key: the comma that joins it to the
        /// entry before, and the colon. The key, text, is written between them as any text is (`emitString`, or `emitStringPart` in windows).
        pub fn beginMapEntry(self: *Self) !void {
            try self.separate(.object);
        }

        pub fn endMapKey(self: *Self) !void {
            try self.writer.writeByte(':');
        }

        pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {
            _ = self;
            _ = Parent;
            _ = name;
            _ = FieldType;
        }

        pub fn endStruct(self: *Self, comptime T: type) !void {
            _ = T;
            _ = self.pop();
            try self.writer.writeByte('}');
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            try self.writer.writeByte('[');
            try self.push(.{ .kind = .array, .first = true });
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = Child;
            _ = index;
            try self.separate(.array);
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            _ = self.pop();
            try self.writer.writeByte(']');
        }

        /// Starts the next member of the open container, which must be a `kind`: the comma after the one before it.
        fn separate(self: *Self, kind: ContainerKind) !void {
            const container = self.current();
            if (container.kind != kind) return error.InvalidJsonState;
            if (!container.first) try self.writer.writeByte(',') else container.first = false;
        }

        fn push(self: *Self, container: Container) !void {
            if (self.stack_len == self.stack.len) return error.JsonNestingTooDeep;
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
    };
}

/// Pull-based JSON reader used by the typed layer.
pub fn JsonDeserializer(comptime Config: type) type {
    return struct {
        /// Where the key record is allocated: the allocator the deserializer was made with.
        allocator: Allocator,
        input: []const u8,
        cfg: Config,
        parser: Parser,
        owns_input: bool,
        can_borrow_strings: bool,
        /// A word the caller keeps with the deserializer, for its own decode hooks to read (`PullReader.userData`).
        user_data: usize = 0,
        /// The memory that the spans of a `wire.Hooked` field point into (`PullReader.wireMemory`).
        wire_memory: ?*const @import("wire.zig").Memory = null,
        /// Where the key of the last member `nextObjectFieldIndex` called unknown starts.
        last_key: usize = 0,
        stack: [meta.max_nesting]ReadContainer = undefined,
        stack_len: usize = 0,
        max_depth: usize = meta.max_nesting,
        /// What is left of `max_items`.
        items_left: meta.Held(Config, "max_items"),
        /// Members collected for an extras field, innermost struct last; see `captureExtra`.
        extras: std.ArrayList(ExtraEntry) = .empty,
        extra_keys: std.ArrayList(u8) = .empty,
        /// The keys of the objects open, each checked for a repeat when its object closes.
        repeats: repeat.Record(RecordedKey, recordedOrder) = .{},

        const Self = @This();

        pub const form = format_form;

        fn initBorrowed(allocator: Allocator, input: []const u8, cfg: Config) Self {
            return init(allocator, input, cfg, false);
        }

        fn initOwned(allocator: Allocator, input: []const u8, cfg: Config) Self {
            return init(allocator, input, cfg, true);
        }

        /// An owned input is a copy, so its strings are never borrowed from it.
        fn init(allocator: Allocator, input: []const u8, cfg: Config, owns_input: bool) Self {
            return .{
                .allocator = allocator,
                .input = input,
                .cfg = cfg,
                .parser = .{ .input = input, .max_string_len = meta.limitOf(cfg, "max_string_len"), .trusted_text = readLimitFlag(cfg, "trusted_text", false) },
                .max_depth = meta.limitOf(cfg, "max_depth"),
                .items_left = .of(cfg),
                .owns_input = owns_input,
                .can_borrow_strings = !owns_input and effectiveBorrowStrings(cfg),
            };
        }

        /// Skips one byte order mark before a whole text, which is not part of it (RFC 8259 section 8.1); offsets count its bytes.
        /// A read of one item inside another text does not call this.
        fn skipByteOrderMark(self: *Self) void {
            if (std.mem.startsWith(u8, self.input, byte_order_mark)) self.parser.index = byte_order_mark.len;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.extras.deinit(self.allocator);
            self.extra_keys.deinit(self.allocator);
            self.repeats.deinit(self.allocator);
            if (self.owns_input) allocator.free(@constCast(self.input));
        }

        pub fn finish(self: *Self) !void {
            _ = self.cfg;
            self.parser.skipWhitespace();
            if (!self.parser.eof()) return error.TrailingCharacters;
        }

        pub fn borrowStrings(self: *Self) bool {
            return self.can_borrow_strings;
        }

        pub fn errorLocation(self: *Self) diagnostic_mod.Location {
            return self.locationAt(self.parser.index);
        }

        pub fn errorOffset(self: *Self) usize {
            return self.parser.index;
        }

        pub fn locationAt(self: *Self, offset: usize) diagnostic_mod.Location {
            return diagnostic_mod.locationFromOffset(self.input, offset);
        }

        /// The value that starts at `offset`, after whitespace, checked with the parser's own grammar.
        pub fn valueAt(self: *Self, offset: usize) diagnostic_mod.Found {
            var parser = self.parser;
            parser.index = offset;
            const kind_of_token = peekValueKind(&parser) catch return .{ .offset = parser.index, .kind = null };
            const start = parser.index;
            const kind: ?diagnostic_mod.Kind = switch (kind_of_token) {
                .null => literalKind(&parser, "null", .null),
                .bool => if (parser.peek() == 't') literalKind(&parser, "true", .bool) else literalKind(&parser, "false", .bool),
                .number => numberKind(&parser),
                .string => .string,
                .array => .array,
                .object => .object,
                .bytes => null,
            };
            return .{ .offset = start, .kind = kind };
        }

        /// The head of a byte field (`typed.ByteItem`): a list of integers or a null, and unless `bytes` is `.list` a string in
        /// that encoding. `max` is the field's `max_len`, to which the string is held as it is read: the text that `max` bytes
        /// take in the encoding.
        pub inline fn readByteItem(self: *Self, allocator: Allocator, comptime max: usize, comptime choice: ?BytesEncoding) !typed.ByteItem {
            self.parser.skipWhitespace();
            const next = self.parser.peek() orelse 0;
            if (next == '[') return .{ .list = (try self.beginList()).items };
            if (next == 'n') {
                try self.readNull();
                return .none;
            }
            const text_max = switch (choice.?) {
                .string => max,
                .base64, .base64url => if (max == std.math.maxInt(usize)) max else (max / 3) *| 4 +| 8,
                .list => {
                    // The kind of what is there, for its own error at the end of the input or at a byte that starts no value.
                    _ = try self.peekKind();
                    return error.UnexpectedType;
                },
            };
            try self.count();
            const parse = if (choice.? == .string) parseText else parseBase64;
            if (comptime max == std.math.maxInt(usize)) return .{ .bytes = try parse(self, allocator) };
            return .{ .bytes = try self.readWithin(allocator, text_max, parse) };
        }

        fn parseText(self: *Self, allocator: Allocator) !StringToken {
            return self.parser.parseStringToken(allocator);
        }

        /// The string at the cursor, decoded as base64 of either alphabet, with or without padding.
        fn parseBase64(self: *Self, allocator: Allocator) !StringToken {
            const codec = &base64_decoder;
            return self.parser.parseBytesToken(allocator, codec);
        }

        pub fn maxStringLen(self: *const Self) usize {
            return self.parser.max_string_len;
        }

        // The typed layer uses this to branch for optionals, enums, and skipping.
        pub fn peekKind(self: *Self) !ValueKind {
            return peekValueKind(&self.parser);
        }

        /// After `peekKind` said `.number`: whether the number is written as an integer (no fraction, no exponent) and fits
        /// `T`, which is not taken. `2.0` is not: an untagged union goes by the token.
        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {
            var parser = self.parser;
            parser.skipWhitespace();
            const parsed = try parser.parseNumberSlice();
            // `parseInt` takes no point and no exponent, so a float token is refused here too.
            _ = std.fmt.parseInt(T, parsed.slice, 10) catch return false;
            return true;
        }

        pub fn readNull(self: *Self) !void {
            try self.count();
            self.parser.skipWhitespace();
            try self.parser.consumeLiteral("null");
        }

        pub fn readBool(self: *Self) !bool {
            try self.count();
            self.parser.skipWhitespace();
            return switch (self.parser.peek() orelse return error.UnexpectedEndOfInput) {
                't' => blk: {
                    try self.parser.consumeLiteral("true");
                    break :blk true;
                },
                'f' => blk: {
                    try self.parser.consumeLiteral("false");
                    break :blk false;
                },
                else => error.UnexpectedToken,
            };
        }

        pub fn readNumber(self: *Self) !Number {
            try self.count();
            self.parser.skipWhitespace();
            return self.parser.parseNumberToken();
        }

        /// An integer field takes a whole number in any spelling: `2`, `2.0`, `1e2` and `12300e-2` are the same number. A
        /// fraction left is `error.UnexpectedType`, and a value out of range `error.IntegerOverflow`.
        pub fn readInt(self: *Self, comptime T: type) !T {
            try self.count();
            self.parser.skipWhitespace();
            const parsed = try self.parser.parseNumberSlice();
            return intFromNumberText(T, parsed.is_float, parsed.slice);
        }

        /// An integer under the serde option `int_text`: a string that holds a JSON number, read as `readInt` reads that number,
        /// or a number. A text of more than `max` bytes, its escapes decoded, is `error.InvalidNumber`, so it needs no memory.
        pub fn readIntText(self: *Self, comptime T: type, comptime max: usize) !T {
            self.parser.skipWhitespace();
            if (self.parser.peek() != '"') return self.readInt(T);
            try self.count();
            var buffer: [max]u8 = undefined;
            const text = switch (try self.parser.parseStringShort(max, &buffer)) {
                .text => |bytes| bytes,
                .long => return error.InvalidNumber,
            };
            // A text without escapes is the input's own bytes, of any length.
            if (text.len > max) return error.InvalidNumber;
            return intFromText(T, text);
        }

        /// A float field takes any number literal. One too large for `T` is `error.FloatOutOfRange`:
        /// `1e999` must not become infinity, which JSON cannot write and a field cannot mean.
        pub fn readFloat(self: *Self, comptime T: type) !T {
            try self.count();
            self.parser.skipWhitespace();
            const parsed = try self.parser.parseNumberSlice();

            return switch (@typeInfo(T)) {
                .comptime_float => @as(T, @floatCast(try parseFiniteFloat(f64, parsed.slice))),
                .float => try parseFiniteFloat(T, parsed.slice),
                else => @compileError("readFloat reads a float, not " ++ @typeName(T)),
            };
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            try self.count();
            self.parser.skipWhitespace();
            return self.parser.parseStringToken(allocator);
        }

        /// `readString` for a field with a `max_len`: a string longer than `max` is refused as it is
        /// built, so an escaped string is not joined into memory the bound exists to deny.
        pub fn readStringMax(self: *Self, allocator: Allocator, max: usize) !StringToken {
            return self.readWithin(allocator, max, readString);
        }

        fn readWithin(self: *Self, allocator: Allocator, max: usize, comptime read: anytype) !StringToken {
            const saved = self.parser.max_string_len;
            defer self.parser.max_string_len = saved;
            if (max < saved) self.parser.max_string_len = max;
            return read(self, allocator) catch |err| if (err == error.StringTooLong and max < saved) error.LengthOutOfBounds else err;
        }

        pub fn beginArray(self: *Self) !void {
            if (try self.beginList() == .none) return error.UnexpectedToken;
        }

        /// The start of an array, or a null in its place (`typed.ListStart`).
        pub inline fn beginList(self: *Self) !typed.ListStart {
            try self.count();
            self.parser.skipWhitespace();
            const first = self.parser.consume();
            if (first != '[') {
                try self.takeEmptyNull(first);
                return .none;
            }
            try self.push(.{ .kind = .array, .first = true });
            return .{ .items = null };
        }

        /// The null whose first byte `first` was taken where an array or an object is due.
        fn takeEmptyNull(self: *Self, first: ?u8) !void {
            if (first != 'n') return error.UnexpectedToken;
            self.parser.index -= 1;
            try self.parser.consumeLiteral("null");
        }

        pub fn beginArrayLen(self: *Self) !?usize {
            try self.beginArray();
            return null;
        }

        pub fn nextArrayItem(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .array) return error.InvalidJsonState;

            self.parser.skipWhitespace();
            if (frame.first) {
                if (self.parser.peek() == ']') {
                    _ = self.parser.consume();
                    _ = self.pop();
                    return false;
                }
                frame.first = false;
                return true;
            }

            const next = self.parser.consume() orelse return error.UnexpectedEndOfInput;
            switch (next) {
                ',' => {
                    self.parser.skipWhitespace();
                    return true;
                },
                ']' => {
                    _ = self.pop();
                    return false;
                },
                else => return error.UnexpectedToken,
            }
        }

        pub fn beginObject(self: *Self) !void {
            if (!try self.beginMap()) return error.UnexpectedToken;
        }

        /// The start of an object: false for a null in its place (`typed.ListStart`).
        pub inline fn beginMap(self: *Self) !bool {
            try self.count();
            self.parser.skipWhitespace();
            const first = self.parser.consume();
            if (first != '{') {
                try self.takeEmptyNull(first);
                return false;
            }
            try self.push(.{ .kind = .object, .first = true, .keys = self.repeats.mark() });
            return true;
        }

        /// Moves to the next key of the map being read: false at its end, with the map closed.
        fn startObjectKey(self: *Self) !bool {
            const frame = self.current();
            if (frame.kind != .object) return error.InvalidJsonState;

            self.parser.skipWhitespace();
            if (frame.first) {
                if (self.parser.peek() == '}') {
                    _ = self.parser.consume();
                    _ = self.pop();
                    return false;
                }
                frame.first = false;
            } else {
                const next = self.parser.consume() orelse return error.UnexpectedEndOfInput;
                switch (next) {
                    ',' => self.parser.skipWhitespace(),
                    '}' => {
                        try self.repeats.close(frame.keys);
                        _ = self.pop();
                        return false;
                    },
                    else => return error.UnexpectedToken,
                }
            }

            if (self.parser.peek() != '"') return error.UnexpectedToken;
            try self.count();
            return true;
        }

        fn endObjectKey(self: *Self) !void {
            self.parser.skipWhitespace();
            if (self.parser.consume() != ':') return error.UnexpectedToken;
        }

        /// The next key of the object being read, recorded for the repeat check when the object closes.
        pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {
            if (!try self.startObjectKey()) return null;
            const start = self.parser.index;
            const key = try self.parser.parseStringToken(allocator);
            errdefer key.deinit(allocator);
            // The parser allocates a key exactly when it has an escape to decode.
            try self.repeats.add(self.allocator, .{ .literal = self.input[start..self.parser.index], .escaped = key.allocated });
            try self.endObjectKey();
            return key;
        }

        /// The next key of a `SortedMap`, not recorded: the sorted map checks its own keys.
        pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {
            if (!try self.startObjectKey()) return null;
            const key = try self.parser.parseStringToken(allocator);
            errdefer key.deinit(allocator);
            try self.endObjectKey();
            return key;
        }

        /// The next key of a union's map (see `readStringShort`), or null at its end.
        pub fn nextObjectKeyShort(self: *Self, comptime cap: usize, buffer: *[cap]u8) !?typed.ObjectKeyShort {
            if (!try self.startObjectKey()) return null;
            const key = try self.parser.parseStringShort(cap, buffer);
            try self.endObjectKey();
            return switch (key) {
                .text => |bytes| .{ .text = bytes },
                .long => .long,
            };
        }

        /// A string compared with names a type declares, read without allocating (see `typed.ShortText`).
        pub fn readStringShort(self: *Self, comptime cap: usize, buffer: *[cap]u8) !typed.ShortText {
            try self.count();
            self.parser.skipWhitespace();
            return self.parser.parseStringShort(cap, buffer);
        }

        /// The next key of a struct's map, matched to one of `T`'s fields where it is read, so a key is not
        /// allocated; one that names no field is `.unknown` and `unknownKey` reads it again.
        pub fn nextObjectFieldIndex(self: *Self, comptime T: type, comptime cfg: anytype) !typed.ObjectFieldLookup {
            if (!try self.startObjectKey()) return .end;
            const start = self.parser.index;
            const cap = comptime typed.longestFieldName(T, cfg);
            var buffer: [cap]u8 = undefined;
            const key = try self.parser.parseStringShort(cap, &buffer);
            const literal = self.input[start..self.parser.index];
            try self.endObjectKey();
            switch (key) {
                .text => |bytes| if (typed.matchStructFieldIndex(T, cfg, bytes)) |index| return .{ .field_index = index },
                .long => {},
            }
            // With unknown members denied and no extras the typed layer fails at once, so a record would only cost memory.
            if (comptime !(meta.effectiveDenyUnknownFields(T, cfg) and meta.extrasField(T) == null)) {
                try self.repeats.add(self.allocator, recordedKey(literal));
            }
            self.last_key = start;
            return .unknown;
        }

        /// The key of the member `nextObjectFieldIndex` called `.unknown`, decoded into the allocator's memory.
        pub fn unknownKey(self: *Self, allocator: Allocator) !StringToken {
            var parser = self.parser;
            parser.index = self.last_key;
            return parser.parseStringToken(allocator);
        }

        /// A reader of the next value of this read, for a wire type's decode hook.
        pub fn pullView(self: *Self, allocator: Allocator) PullReader(Config) {
            return PullReader(Config).view(self, allocator);
        }

        /// Where the extras of a struct begin, so a struct read inside another keeps its own.
        pub fn extrasMark(self: *Self) usize {
            return self.extras.items.len;
        }

        /// Takes the member whose value is next: `key` is its decoded name, and the value is checked
        /// and kept as the text it was read from. The lists live as long as the reader, so they are the reader's memory and not that of
        /// the typed read, whose allocator a decode hook may choose.
        pub fn captureExtra(self: *Self, key: []const u8) !void {
            self.parser.skipWhitespace();
            const start = self.parser.index;
            try self.skipValue(self.allocator);
            const key_start = self.extra_keys.items.len;
            try self.extra_keys.appendSlice(self.allocator, key);
            try self.extras.append(self.allocator, .{ .key_start = key_start, .key_len = key.len, .value_start = start, .value_end = self.parser.index });
        }

        /// Ends the extras since `mark` as one object, its members in input order and each value as
        /// it was read, owned by the caller. With none it is null, or `{}` when `want_empty`.
        pub fn finishExtras(self: *Self, allocator: Allocator, mark: usize, want_empty: bool) !?[]u8 {
            const entries = self.extras.items[mark..];
            defer {
                if (entries.len != 0) self.extra_keys.items.len = entries[0].key_start;
                self.extras.items.len = mark;
            }
            if (entries.len == 0 and !want_empty) return null;

            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            // The writer only fails when it cannot allocate.
            self.writeExtras(&out.writer, entries) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
            return try out.toOwnedSlice();
        }

        fn writeExtras(self: *Self, writer: *std.Io.Writer, entries: []const ExtraEntry) !void {
            try writer.writeByte('{');
            for (entries, 0..) |entry, index| {
                if (index != 0) try writer.writeByte(',');
                try writeEscapedString(writer, self.extra_keys.items[entry.key_start..][0..entry.key_len]);
                try writer.writeByte(':');
                try writer.writeAll(self.input[entry.value_start..entry.value_end]);
            }
            try writer.writeByte('}');
        }

        pub const raw_format: typed.RawFormat = .json;

        /// The next value as the text it was read from, without the whitespace around it.
        pub fn readRaw(self: *Self, allocator: Allocator) !StringToken {
            // The item is checked, not kept: what it decodes on the way (an escaped string or member name) is the reader's own, as in CBOR.
            _ = allocator;
            self.parser.skipWhitespace();
            const start = self.parser.index;
            try self.skipValue(self.allocator);
            return .{ .bytes = self.input[start..self.parser.index], .allocated = false };
        }

        pub fn skipValue(self: *Self, allocator: Allocator) !void {
            switch (try self.peekKind()) {
                .null => try self.readNull(),
                .bool => _ = try self.readBool(),
                // Skipping checks the grammar and nothing more: a number too large for any type is still JSON.
                .number => {
                    try self.count();
                    _ = try self.parser.parseNumberSlice();
                },
                .bytes => {
                    const token = try self.readString(allocator);
                    token.deinit(allocator);
                },
                .string => {
                    const token = try self.readString(allocator);
                    token.deinit(allocator);
                },
                .array => {
                    try self.beginArray();
                    while (try self.nextArrayItem()) {
                        try self.skipValue(allocator);
                    }
                },
                .object => {
                    try self.beginObject();
                    while (try self.nextObjectField(allocator)) |field_name| {
                        field_name.deinit(allocator);
                        try self.skipValue(allocator);
                    }
                },
            }
        }

        /// Counts one value against `max_items`.
        fn count(self: *Self) !void {
            try self.items_left.take(1);
        }

        fn push(self: *Self, container: ReadContainer) !void {
            if (self.stack_len >= self.max_depth) return error.JsonNestingTooDeep;
            self.stack[self.stack_len] = container;
            self.stack_len += 1;
        }

        fn pop(self: *Self) ReadContainer {
            self.stack_len -= 1;
            return self.stack[self.stack_len];
        }

        fn current(self: *Self) *ReadContainer {
            return &self.stack[self.stack_len - 1];
        }
    };
}

/// A pull reader over a JSON text: `next` returns the events of one value in order, for a shape
/// that is only known while reading; see `cbor.PullReader`. Object keys arrive as text events. A
/// text event is valid until the next call. The input must outlive the reader.
pub fn pullReader(allocator: Allocator, input: []const u8, comptime cfg: anytype) !PullReader(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return PullReader(@TypeOf(cfg)).init(allocator, input, cfg);
}

pub fn PullReader(comptime Config: type) type {
    return struct {
        d: *JsonDeserializer(Config),
        /// Whether this reader made `d` and frees it; see `cbor.PullReader`.
        owns: bool,
        base: usize,
        allocator: Allocator,
        scratch: ?[]u8 = null,
        done: bool = false,
        /// Whether an object frame, by depth, has read a key and expects its value.
        want_value: [meta.max_nesting]bool = @splat(false),

        const Self = @This();

        fn init(allocator: Allocator, input: []const u8, cfg: Config) !Self {
            const d = try allocator.create(JsonDeserializer(Config));
            d.* = JsonDeserializer(Config).initBorrowed(allocator, input, cfg);
            d.skipByteOrderMark();
            return .{ .d = d, .owns = true, .base = 0, .allocator = allocator };
        }

        /// A reader of the next value of a deserializer that is already reading.
        pub fn view(d: *JsonDeserializer(Config), allocator: Allocator) Self {
            return .{ .d = d, .owns = false, .base = d.stack_len, .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.release();
            if (self.owns) {
                self.d.deinit(self.allocator);
                self.allocator.destroy(self.d);
            }
        }

        /// The whole item as a `T`, read by the typed layer with the deserializer's mode and limits and
        /// `serde_cfg`: for a decode hook whose type is a schema type with some fixed layout around
        /// it. Only before the first event; it takes the item, so the reader is done after it.
        pub fn readTyped(self: *Self, comptime T: type, allocator: Allocator, comptime serde_cfg: anytype) !T {
            self.release();
            if (self.done or self.d.stack_len != self.base) return error.InvalidJsonState;
            const value = try typed.deserialize(T, allocator, self.d, serde_cfg);
            self.done = self.d.stack_len == self.base;
            return value;
        }

        /// The caller's word set on the deserializer (`user_data`), for its own hooks.
        pub fn userData(self: *const Self) usize {
            return self.d.user_data;
        }

        /// The memory set on the deserializer (`wire_memory`), which a `wire.Hooked` field places its value in.
        pub fn wireMemory(self: *const Self) ?*const @import("wire.zig").Memory {
            return self.d.wire_memory;
        }

        /// The next event, or null after the value is complete.
        pub fn next(self: *Self) !?typed.Event {
            self.release();
            const d = self.d;
            if (d.stack_len == self.base) {
                if (self.done) return null;
                const event = try self.valueEvent();
                if (d.stack_len == self.base) self.done = true;
                return event;
            }
            const frame = d.current();
            const depth = d.stack_len - 1;
            switch (frame.kind) {
                .array => {
                    if (!try d.nextArrayItem()) {
                        self.done = d.stack_len == self.base;
                        return .array_end;
                    }
                    return try self.valueEvent();
                },
                .object => {
                    if (self.want_value[depth]) {
                        self.want_value[depth] = false;
                        return try self.valueEvent();
                    }
                    const key = (try d.nextObjectField(self.allocator)) orelse {
                        self.done = d.stack_len == self.base;
                        return .map_end;
                    };
                    self.want_value[depth] = true;
                    return .{ .text = self.keep(key) };
                },
            }
        }

        /// The next value whole, as the bytes it was read from: what `readRaw` gives a `Raw` field. For
        /// a wire type's decode hook, which can return the span it consumed. Call it where a value is
        /// expected, as `next` would return one. The item is checked as the mode and limits say, and
        /// the bytes are valid as long as the input is. An end or a map key where a value is due is
        /// `error.UnexpectedType`.
        pub fn raw(self: *Self) ![]const u8 {
            self.release();
            const d = self.d;
            if (d.stack_len == self.base) {
                if (self.done) return error.UnexpectedEndOfInput;
                const token = try d.readRaw(self.allocator);
                self.done = d.stack_len == self.base;
                return token.bytes;
            }
            const depth = d.stack_len - 1;
            switch (d.current().kind) {
                .array => {
                    if (!try d.nextArrayItem()) {
                        self.done = d.stack_len == self.base;
                        return error.UnexpectedType;
                    }
                },
                .object => {
                    if (!self.want_value[depth]) return error.UnexpectedType;
                    self.want_value[depth] = false;
                },
            }
            return (try d.readRaw(self.allocator)).bytes;
        }

        /// Consumes the next value whole; see `cbor.PullReader.skip`.
        pub fn skip(self: *Self) !void {
            var depth: usize = 0;
            while (try self.next()) |event| {
                switch (event) {
                    .array_begin, .map_begin => depth += 1,
                    .array_end, .map_end => {
                        if (depth == 0) return error.UnexpectedType;
                        depth -= 1;
                    },
                    else => {},
                }
                if (depth == 0) return;
            }
        }

        /// After the last event: nothing but whitespace follows.
        pub fn finish(self: *Self) !void {
            if (!self.done) return error.UnexpectedEndOfInput;
            try self.d.finish();
        }

        fn release(self: *Self) void {
            if (self.scratch) |bytes| self.allocator.free(bytes);
            self.scratch = null;
        }

        fn keep(self: *Self, token: StringToken) []const u8 {
            if (token.allocated) self.scratch = @constCast(token.bytes);
            return token.bytes;
        }

        fn valueEvent(self: *Self) !typed.Event {
            const d = self.d;
            switch (try d.peekKind()) {
                .null => {
                    try d.readNull();
                    return .null;
                },
                .bool => return .{ .bool = try d.readBool() },
                .number => return switch (try d.readNumber()) {
                    .integer => |value| .{ .integer = value },
                    .float => |value| .{ .float = value },
                },
                .string => return .{ .text = self.keep(try d.readString(self.allocator)) },
                .array => {
                    try d.beginArray();
                    self.want_value[d.stack_len - 1] = false;
                    return .{ .array_begin = null };
                },
                .object => {
                    try d.beginObject();
                    self.want_value[d.stack_len - 1] = false;
                    return .{ .map_begin = null };
                },
                .bytes => unreachable,
            }
        }
    };
}

/// A writer for a wire type's encode hook: values go out as they are written, with no buffering
/// and no allocation. A map's items are keys (text) and values alternately, in the order the caller
/// wants them written. It keeps the guarantees of `ValueWriter` that it can without buffering: the
/// lengths given to `beginArray` and `beginMap` are met exactly (`error.LengthMismatch`; JSON does not
/// state them, but the same hook writes CBOR), nesting is at most 128 with the containers around the hook's
/// item included (`error.JsonNestingTooDeep`), text is UTF-8, `writeRaw` takes one valid JSON value, and
/// `finish` says the one item is complete. Bytes are written as the `bytes` choice that reaches the hook's type says (without one
/// `writeBytes` does not compile), and a NaN or infinity is refused.
///
/// Outside a canonical write a map's keys are written as given, repeated ones too, and a read refuses a repeated key.
///
/// In a canonical write (`WriteConfig.canonical`) numbers follow the exactness rule (`error.InexactNumber`), `writeRaw` takes only
/// canonical text (`error.NonCanonicalJson`), and the keys of a map must come in strictly rising UTF-16 order (`error.NonCanonicalJson`;
/// a repeated key is `error.DuplicateField`). The encoder keeps the key before the one being written; the keys of the open maps share `key_capacity` bytes
/// (`error.KeyTooLong`). In a `serializeCanonical` write the encoder writes through a canonical `ValueWriter` instead, so keys may come
/// in any order and are sorted when the map closes.
pub fn Encoder(comptime choice: ?BytesEncoding) type {
    return struct {
        const Self = @This();
        writer: *std.Io.Writer,
        trusted_text: bool = false,
        canonical: bool = false,
        /// Set by a `.canonical_buffered` write: where the values go, instead of `writer`.
        buffered: ?*ValueWriter(null) = null,
        frames: [128]struct { kind: ContainerKind, first: bool, expect_key: bool, remaining: u64, keys: usize = 0, prev_len: usize = 0 } = undefined,
        depth: usize = 0,
        /// The containers the write has open around the hook's item, which count against the nesting bound.
        outer: usize = 0,
        root_done: bool = false,
        /// The keys last written by the canonical maps that are open, one after another: a map keeps the key before the one being written
        /// at `Frame.keys`, and the next map's start is after it.
        key_buf: [key_capacity]u8 = undefined,
        key_top: usize = 0,

        /// The most a map key can take in a canonical write, with the key before it.
        pub const key_capacity = 1024;

        pub fn writeNull(self: *Self) !void {
            try self.beforeValue();
            if (self.buffered) |values| try values.writeNull() else try self.writer.writeAll("null");
            self.afterValue();
        }

        pub fn writeBool(self: *Self, value: bool) !void {
            try self.beforeValue();
            if (self.buffered) |values| try values.writeBool(value) else try self.writer.writeAll(if (value) "true" else "false");
            self.afterValue();
        }

        pub fn writeInt(self: *Self, value: i128) !void {
            try self.beforeValue();
            if (self.buffered) |values| {
                try values.writeInt(value);
            } else if (self.canonical) {
                try writeCanonicalInteger(self.writer, value);
            } else {
                try self.writer.print("{}", .{value});
            }
            self.afterValue();
        }

        pub fn writeFloat(self: *Self, value: f64) !void {
            if (!std.math.isFinite(value)) return error.NonFiniteFloat;
            try self.beforeValue();
            var buffer: [float_text_max]u8 = undefined;
            if (self.buffered) |values| {
                try values.writeFloat(value);
            } else if (self.canonical) {
                try self.writer.writeAll(canonicalNumberText(&buffer, value));
            } else {
                try self.writer.writeAll(floatText(&buffer, value));
            }
            self.afterValue();
        }

        /// In a map's key position, this is the key.
        pub fn writeText(self: *Self, value: []const u8) !void {
            if (self.depth != 0) {
                const frame = &self.frames[self.depth - 1];
                if (frame.kind == .object and frame.expect_key) {
                    if (frame.remaining == 0) return error.LengthMismatch;
                    if (self.buffered) |values| {
                        try values.writeText(value);
                    } else {
                        if (self.canonical) try self.acceptKey(frame, value);
                        if (!frame.first) try self.writer.writeByte(',');
                        try writeStringText(self.writer, value, self.trusted_text);
                        try self.writer.writeByte(':');
                    }
                    frame.first = false;
                    frame.expect_key = false;
                    frame.remaining -= 1;
                    return;
                }
            }
            try self.beforeValue();
            if (self.buffered) |values| try values.writeText(value) else try writeStringText(self.writer, value, self.trusted_text);
            self.afterValue();
        }

        pub fn writeBytes(self: *Self, value: []const u8) !void {
            const encoding = choice orelse @compileError("this encode hook writes bytes, and no `bytes` choice reaches its type: " ++
                "state the serde option `bytes` (.string, .base64, .base64url or .list) on the type or in the call");
            // A list is a container, which counts for the nesting limit.
            if (comptime encoding == .list) if (self.outer + self.depth >= self.frames.len) return error.JsonNestingTooDeep;
            try self.beforeValue();
            if (self.buffered) |values| try values.writeBytesAs(encoding, value) else try writeBytesText(self.writer, encoding, value);
            self.afterValue();
        }

        /// One JSON value that is already text, checked first: canonical text in a canonical write.
        pub fn writeRaw(self: *Self, text: []const u8) !void {
            if (self.buffered == null) {
                const depth = self.outer + self.depth;
                if (self.canonical) try verifyCanonicalAt(text, depth) else try verifyText(text, depth);
            }
            try self.beforeValue();
            if (self.buffered) |values| try values.writeRaw(text) else try self.writer.writeAll(text);
            self.afterValue();
        }

        pub fn beginArray(self: *Self, len: usize) !void {
            try self.beforeValue();
            try self.push(.array, len);
            if (self.buffered) |values| try values.beginArray() else try self.writer.writeByte('[');
        }

        pub fn endArray(self: *Self) !void {
            if (self.depth == 0 or self.frames[self.depth - 1].kind != .array) return error.UnbalancedContainers;
            if (self.frames[self.depth - 1].remaining != 0) return error.LengthMismatch;
            if (self.buffered) |values| try values.endArray() else try self.writer.writeByte(']');
            self.depth -= 1;
            self.afterValue();
        }

        pub fn beginMap(self: *Self, len: usize) !void {
            try self.beforeValue();
            try self.push(.object, std.math.mul(u64, len, 2) catch return error.LengthMismatch);
            if (self.buffered) |values| try values.beginMap() else try self.writer.writeByte('{');
        }

        pub fn endMap(self: *Self) !void {
            if (self.depth == 0 or self.frames[self.depth - 1].kind != .object or !self.frames[self.depth - 1].expect_key) return error.UnbalancedContainers;
            if (self.frames[self.depth - 1].remaining != 0) return error.LengthMismatch;
            if (self.buffered) |values| try values.endMap() else try self.writer.writeByte('}');
            self.key_top = self.frames[self.depth - 1].keys;
            self.depth -= 1;
            self.afterValue();
        }

        /// After the item: it is complete, and nothing is open.
        pub fn finish(self: *Self) !void {
            if (self.depth != 0 or !self.root_done) return error.LengthMismatch;
        }

        /// The key must sort after the one before it, which it then replaces in the key buffer.
        fn acceptKey(self: *Self, frame: anytype, key: []const u8) !void {
            const start = frame.keys + frame.prev_len;
            if (key.len > key_capacity - start) return error.KeyTooLong;
            if (!frame.first) switch (meta.utf16Order(self.key_buf[frame.keys..][0..frame.prev_len], key)) {
                .lt => {},
                .eq => return error.DuplicateField,
                .gt => return error.NonCanonicalJson,
            };
            std.mem.copyForwards(u8, self.key_buf[frame.keys..][0..key.len], key);
            frame.prev_len = key.len;
            self.key_top = frame.keys + key.len;
        }

        fn beforeValue(self: *Self) !void {
            if (self.depth == 0) {
                if (self.root_done) return error.LengthMismatch;
                return;
            }
            const frame = &self.frames[self.depth - 1];
            if (frame.remaining == 0) return error.LengthMismatch;
            switch (frame.kind) {
                .array => {
                    if (!frame.first and self.buffered == null) try self.writer.writeByte(',');
                    frame.first = false;
                },
                .object => if (frame.expect_key) return error.UnexpectedType,
            }
        }

        fn afterValue(self: *Self) void {
            if (self.depth == 0) {
                self.root_done = true;
                return;
            }
            const frame = &self.frames[self.depth - 1];
            frame.remaining -= 1;
            if (frame.kind == .object) frame.expect_key = true;
        }

        fn push(self: *Self, kind: ContainerKind, len: u64) !void {
            if (self.outer + self.depth >= self.frames.len) return error.JsonNestingTooDeep;
            self.frames[self.depth] = .{ .kind = kind, .first = true, .expect_key = true, .remaining = len, .keys = self.key_top };
            self.depth += 1;
        }
    };
}

/// A writer for a value whose shape is only known while writing; see `cbor.ValueWriter`. A map's
/// keys are text, and the map is buffered until it closes, so that its members can be put in the order of
/// `cfg.key_order` (`KeyOrder`, `written` by default) and a repeated key is `error.DuplicateField`. Arrays
/// are written as they come. A NaN or infinity is refused.
/// With `cfg.canonical` the writer puts out RFC 8785 text: every map is sorted by UTF-16 order of its keys whatever `key_order` says, a
/// number must be carried exactly by its canonical text (`error.InexactNumber`), and `writeRaw` canonicalizes its text (`canonicalize`).
/// Bytes are written as `cfg.bytes` says, which a writer that writes none leaves out: `writeBytes`, and `writeEvent` with it, do
/// not compile without it.
/// `cfg` may set `key_order`, `canonical`, `bytes`, `trusted_text` and `max_container_bytes`: the most output the buffer of one open map
/// may hold (default unbounded). A map is held whole to be sorted, with the arrays inside it, so this bounds the one place the
/// writer buffers: a write that would pass it is `error.ContainerTooLarge`, before anything is allocated for it. Output
/// outside every map goes straight to `writer` and is not counted.
pub fn valueWriter(allocator: Allocator, writer: *std.Io.Writer, comptime cfg: anytype) ValueWriter(meta.callBytes(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{ "bytes", "max_container_bytes" });
    var result = ValueWriter(meta.callBytes(cfg)).init(allocator, writer);
    if (comptime meta.hasField(@TypeOf(cfg), "key_order")) result.key_order = cfg.key_order;
    result.trusted_text = readLimitFlag(cfg, "trusted_text", false);
    result.canonical = readLimitFlag(cfg, "canonical", false);
    if (comptime meta.hasField(@TypeOf(cfg), "max_container_bytes")) result.max_container_bytes = @field(cfg, "max_container_bytes");
    return result;
}

pub fn ValueWriter(comptime choice: ?BytesEncoding) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        out: *std.Io.Writer,
        key_order: KeyOrder = .written,
        trusted_text: bool = false,
        /// RFC 8785 text; see `valueWriter`.
        canonical: bool = false,
        max_container_bytes: usize = std.math.maxInt(usize),
        frames: [128]Frame = undefined,
        depth: usize = 0,
        /// The containers a typed write has open around the value, for the writer of its encode hook: a `Raw` nests inside them.
        outer: usize = 0,

        const Frame = struct {
            kind: ContainerKind,
            /// Only a map owns a buffer; an array writes to the map around it, or to the output.
            buf: std.Io.Writer.Allocating,
            first: bool = true,
            entries: std.ArrayList(Entry) = .empty,
            /// The key text of every entry, back to back.
            keys: std.ArrayList(u8) = .empty,
            expect_key: bool = true,
            entry_start: usize = 0,
            key_start: usize = 0,
            key_len: usize = 0,
        };

        /// A map entry: its key text in `keys`, and its `"key":value` text in the buffer.
        const Entry = struct { key_start: usize, key_len: usize, start: usize, end: usize };

        fn init(allocator: Allocator, writer: *std.Io.Writer) Self {
            return .{ .allocator = allocator, .out = writer };
        }

        /// Releases the buffers of containers still open.
        pub fn deinit(self: *Self) void {
            for (self.frames[0..self.depth]) |*frame| self.release(frame);
            self.depth = 0;
        }

        /// After the last value: every container is closed.
        pub fn finish(self: *Self) !void {
            if (self.depth != 0) return error.UnbalancedContainers;
        }

        /// Refuses `add` bytes more in the buffer of the map that holds the output at `level` open containers when they would pass
        /// `max_container_bytes`.
        fn roomAt(self: *Self, level: usize, add: usize) !void {
            var at = level;
            while (at > 0) : (at -= 1) {
                if (self.frames[at - 1].kind != .object) continue;
                const used = self.frames[at - 1].buf.written().len;
                if (add > self.max_container_bytes -| used) return error.ContainerTooLarge;
                return;
            }
        }

        fn room(self: *Self, add: usize) !void {
            try self.roomAt(self.depth, add);
        }

        /// `room` for a string that takes `extra` bytes more than its escaped text. The text is measured only when there is a limit
        /// to compare it with: an unbounded writer would scan every string a second time for nothing.
        fn roomText(self: *Self, value: []const u8, extra: usize) !void {
            if (self.max_container_bytes == std.math.maxInt(usize)) return;
            try self.room(escapedLen(value) + extra);
        }

        pub fn writeNull(self: *Self) !void {
            try self.beforeValue();
            try self.room(5);
            try self.put("null");
            try self.afterValue();
        }

        pub fn writeBool(self: *Self, value: bool) !void {
            try self.beforeValue();
            try self.room(6);
            try self.put(if (value) "true" else "false");
            try self.afterValue();
        }

        pub fn writeInt(self: *Self, value: i128) !void {
            var buffer: [float_text_max]u8 = undefined;
            const text = if (self.canonical) try canonicalIntegerText(&buffer, value) else null;
            try self.beforeValue();
            if (text) |canonical_text| {
                try self.room(canonical_text.len + 1);
                try self.put(canonical_text);
            } else {
                try self.room(std.fmt.count("{}", .{value}) + 1);
                const out = self.sink();
                out.print("{}", .{value}) catch |err| return self.failed(out, err);
            }
            try self.afterValue();
        }

        pub fn writeFloat(self: *Self, value: f64) !void {
            if (!std.math.isFinite(value)) return error.NonFiniteFloat;
            try self.beforeValue();
            var buffer: [float_text_max]u8 = undefined;
            const text = if (self.canonical) canonicalNumberText(&buffer, value) else floatText(&buffer, value);
            try self.room(text.len + 1);
            try self.put(text);
            try self.afterValue();
        }

        /// In a map's key position, this is the key.
        pub fn writeText(self: *Self, value: []const u8) !void {
            if (self.depth != 0) {
                const frame = &self.frames[self.depth - 1];
                if (frame.kind == .object and frame.expect_key) {
                    const out = &frame.buf.writer;
                    // The key and its colon, and the comma that will join the entry to the one before it.
                    try self.roomText(value, 3 + 1);
                    frame.entry_start = frame.buf.written().len;
                    writeStringText(out, value, self.trusted_text) catch |err| return self.failed(out, err);
                    out.writeByte(':') catch |err| return self.failed(out, err);
                    frame.key_start = frame.keys.items.len;
                    frame.key_len = value.len;
                    try frame.keys.appendSlice(self.allocator, value);
                    frame.expect_key = false;
                    return;
                }
            }
            try self.beforeValue();
            try self.roomText(value, 1);
            const out = self.sink();
            writeStringText(out, value, self.trusted_text) catch |err| return self.failed(out, err);
            try self.afterValue();
        }

        pub fn writeBytes(self: *Self, value: []const u8) !void {
            try self.writeBytesAs(choice orelse @compileError("this writer writes bytes, so it states how: set `bytes` (.string, " ++
                ".base64, .base64url or .list) in its config"), value);
        }

        fn writeBytesAs(self: *Self, comptime encoding: BytesEncoding, value: []const u8) !void {
            // A list is a container, which counts for the nesting limit.
            if (comptime encoding == .list) if (self.outer + self.depth >= self.frames.len) return error.JsonNestingTooDeep;
            try self.beforeValue();
            switch (encoding) {
                .string => try self.roomText(value, 1),
                .base64, .base64url => try self.room(base64Encoder(encoding).calcSize(value.len) + 3),
                .list => if (self.max_container_bytes != std.math.maxInt(usize)) try self.room(byteArrayLen(value) + 1),
            }
            const out = self.sink();
            writeBytesText(out, encoding, value) catch |err| return self.failed(out, err);
            try self.afterValue();
        }

        /// Writes JSON text that is already valid: a `Raw` that was read, say. It is checked first. A canonical writer puts it in
        /// canonical form first (`canonicalize`), so a `Raw` read from any JSON comes out as RFC 8785 text.
        pub fn writeRaw(self: *Self, text: []const u8) !void {
            if (self.canonical) {
                const canonical_text = try canonicalizeItem(self.allocator, text, self.outer + self.depth);
                defer self.allocator.free(canonical_text);
                try self.beforeValue();
                try self.room(canonical_text.len + 1);
                try self.put(canonical_text);
                return self.afterValue();
            }
            try verifyText(text, self.outer + self.depth);
            try self.beforeValue();
            try self.room(text.len + 1);
            try self.put(text);
            try self.afterValue();
        }

        /// Writes a number text that the caller has checked is canonical (`canonicalizeNumber`), with no second parse.
        pub fn writeCanonicalNumber(self: *Self, text: []const u8) !void {
            try self.beforeValue();
            try self.room(text.len + 1);
            try self.put(text);
            try self.afterValue();
        }

        pub fn beginArray(self: *Self) !void {
            try self.beforeValue();
            try self.room(2);
            try self.push(.array);
            try self.put("[");
        }

        pub fn endArray(self: *Self) !void {
            if (self.depth == 0 or self.frames[self.depth - 1].kind != .array) return error.UnbalancedContainers;
            try self.room(1);
            try self.put("]");
            self.depth -= 1;
            try self.afterValue();
        }

        pub fn beginMap(self: *Self) !void {
            try self.beforeValue();
            try self.push(.object);
        }

        pub fn endMap(self: *Self) !void {
            if (self.depth == 0 or self.frames[self.depth - 1].kind != .object) return error.UnbalancedContainers;
            const frame = &self.frames[self.depth - 1];
            if (!frame.expect_key) return error.UnbalancedContainers;
            const body = frame.buf.written();
            const keys = frame.keys.items;
            const entries = frame.entries.items;
            const Order = struct {
                keys: []const u8,
                canonical: bool,
                fn less(ctx: @This(), a: Entry, b: Entry) bool {
                    const x = ctx.keys[a.key_start..][0..a.key_len];
                    const y = ctx.keys[b.key_start..][0..b.key_len];
                    if (ctx.canonical) return meta.utf16Order(x, y) == .lt;
                    if (x.len != y.len) return x.len < y.len;
                    return std.mem.lessThan(u8, x, y);
                }
                fn written(_: void, a: Entry, b: Entry) bool {
                    return a.start < b.start;
                }
            };
            std.sort.pdq(Entry, entries, Order{ .keys = keys, .canonical = self.canonical }, Order.less);
            for (entries[@min(1, entries.len)..], 0..) |entry, previous| {
                const before = entries[previous];
                if (std.mem.eql(u8, keys[before.key_start..][0..before.key_len], keys[entry.key_start..][0..entry.key_len])) return error.DuplicateField;
            }
            // A writer of the written order sorts only to find a repeated key, and writes the entries as they came.
            if (self.key_order == .written and !self.canonical) std.sort.pdq(Entry, entries, {}, Order.written);
            // The map's text goes to the map around it: its entries, the commas between them and the braces.
            try self.roomAt(self.depth - 1, body.len + entries.len + 2);
            const out = self.sinkAt(self.depth - 1);
            writeMap(out, body, entries) catch |err| return self.failed(out, err);
            self.release(frame);
            self.depth -= 1;
            try self.afterValue();
        }

        /// The error of a write to `out` that failed with `err`. A buffer of the writer only allocates, so it fails to write only
        /// when it cannot allocate.
        fn failed(self: *const Self, out: *std.Io.Writer, err: anytype) (@TypeOf(err) || error{OutOfMemory}) {
            return if (err == error.WriteFailed and out != self.out) error.OutOfMemory else err;
        }

        fn writeMap(out: *std.Io.Writer, body: []const u8, entries: []const Entry) !void {
            try out.writeByte('{');
            for (entries, 0..) |entry, index| {
                if (index != 0) try out.writeByte(',');
                try out.writeAll(body[entry.start..entry.end]);
            }
            try out.writeByte('}');
        }

        /// Writes one event of a pull read, so a reader can be copied into a writer.
        pub fn writeEvent(self: *Self, event: typed.Event) !void {
            switch (event) {
                .null => try self.writeNull(),
                .bool => |value| try self.writeBool(value),
                .integer => |value| try self.writeInt(value),
                .float => |value| try self.writeFloat(value),
                .text => |value| try self.writeText(value),
                .bytes => |value| try self.writeBytes(value),
                .array_begin => try self.beginArray(),
                .array_end => try self.endArray(),
                .map_begin => try self.beginMap(),
                .map_end => try self.endMap(),
            }
        }

        /// Where the text of the innermost open container goes: its own buffer if it is a map, else
        /// the buffer of the nearest map around it, else the output.
        fn sink(self: *Self) *std.Io.Writer {
            return self.sinkAt(self.depth);
        }

        fn sinkAt(self: *Self, depth: usize) *std.Io.Writer {
            var level = depth;
            while (level > 0) : (level -= 1) {
                if (self.frames[level - 1].kind == .object) return &self.frames[level - 1].buf.writer;
            }
            return self.out;
        }

        /// Writes `bytes` where the innermost open container's text goes.
        fn put(self: *Self, bytes: []const u8) !void {
            const out = self.sink();
            out.writeAll(bytes) catch |err| return self.failed(out, err);
        }

        /// Separates an array element from the one before it, and refuses a value where a key is due.
        fn beforeValue(self: *Self) !void {
            if (self.depth == 0) return;
            const frame = &self.frames[self.depth - 1];
            switch (frame.kind) {
                .array => {
                    if (!frame.first) try self.put(",");
                    frame.first = false;
                },
                .object => if (frame.expect_key) return error.UnexpectedType,
            }
        }

        /// Closes the entry of a map whose value was just written.
        fn afterValue(self: *Self) !void {
            if (self.depth == 0) return;
            const frame = &self.frames[self.depth - 1];
            if (frame.kind != .object) return;
            try frame.entries.append(self.allocator, .{ .key_start = frame.key_start, .key_len = frame.key_len, .start = frame.entry_start, .end = frame.buf.written().len });
            frame.expect_key = true;
        }

        fn push(self: *Self, kind: ContainerKind) !void {
            if (self.depth >= self.frames.len) return error.JsonNestingTooDeep;
            self.frames[self.depth] = .{ .kind = kind, .buf = if (kind == .object) .init(self.allocator) else undefined };
            self.depth += 1;
        }

        fn release(self: *Self, frame: *Frame) void {
            if (frame.kind != .object) return;
            frame.buf.deinit();
            frame.entries.deinit(self.allocator);
            frame.keys.deinit(self.allocator);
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

/// A typed write in canonical form (RFC 8785). Unlike a write with `WriteConfig.canonical`, which streams and takes no allocator, it
/// allocates for what needs memory: a `SortedMap` is sorted through an index, a `Raw` item, an extras object and the text of an
/// encode hook are canonicalized, so none of them has to be canonical already, and an encode hook's keys may come in any order.
/// `format_cfg` may set `trusted_text`; `canonical` is set here.
pub fn serializeCanonical(
    allocator: Allocator,
    writer: *std.Io.Writer,
    value: anytype,
    comptime serde_cfg: anytype,
    comptime format_cfg: anytype,
) !void {
    comptime meta.checkOptions(WriteConfig, format_cfg, &.{});
    const cfg: WriteConfig = comptime .{
        .trusted_text = readLimitFlag(format_cfg, "trusted_text", false),
        .canonical = true,
    };
    var serializer_state = JsonSerializer(WriteConfig, .canonical_buffered).init(writer, cfg);
    serializer_state.allocator = allocator;
    defer serializer_state.deinit();
    try typed.serializeInto(&serializer_state, value, serde_cfg, @This(), cfg);
}

/// The canonical form of an item a write holds, which has no input limit of its own: the write put no bound on the item either.
/// `outer` is how many containers the write has open around the item, which the item's own nesting adds to.
fn canonicalizeItem(allocator: Allocator, bytes: []const u8, outer: usize) ![]u8 {
    // Not `sliceDeserializer`: the item goes inside another text, where a byte order mark is not before the text.
    var reader = JsonDeserializer(@TypeOf(.{})).initBorrowed(allocator, bytes, .{});
    defer reader.deinit(allocator);
    reader.max_depth -= outer;
    return canonicalizeFrom(allocator, &reader);
}

/// The canonical form (RFC 8785) of one JSON text. The caller owns the result. A number is kept exactly or refused: its canonical
/// text must have its decimal value (`error.InexactNumber`; `1.0`, `1e2` and `0.1` pass, `9007199254740993` does not). A repeated
/// key is `error.DuplicateField`, and text that is not JSON gets the reader's errors.
pub fn canonicalize(allocator: Allocator, bytes: []const u8) ![]u8 {
    return canonicalizeWith(allocator, bytes, .{});
}

/// `canonicalize` with the read limits of a `ReadConfig` (`limits`). An input longer than `max_input_bytes` is
/// `error.StreamTooLong`.
pub fn canonicalizeWith(allocator: Allocator, bytes: []const u8, comptime read_cfg: anytype) ![]u8 {
    if (bytes.len > meta.limitOf(read_cfg, "max_input_bytes")) return error.StreamTooLong;
    var reader = try sliceDeserializer(allocator, bytes, read_cfg);
    defer reader.deinit(allocator);
    return canonicalizeFrom(allocator, &reader);
}

/// The canonical form of the one value `reader` holds.
fn canonicalizeFrom(allocator: Allocator, reader: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    // The reader has checked the text as far as its config says, and the writer takes that as it is.
    var writer = valueWriter(allocator, &out.writer, .{ .canonical = true, .trusted_text = true });
    defer writer.deinit();
    // Every buffer the writer fills only allocates, so it fails to write only when it cannot allocate.
    canonicalizeValue(reader, &writer, allocator) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    try reader.finish();
    try writer.finish();
    return out.toOwnedSlice();
}

fn canonicalizeValue(reader: anytype, writer: *ValueWriter(null), allocator: Allocator) anyerror!void {
    switch (try reader.peekKind()) {
        .null => {
            try reader.readNull();
            try writer.writeNull();
        },
        .bool => try writer.writeBool(try reader.readBool()),
        .number => {
            const token = try reader.readRaw(allocator);
            var buffer: [float_text_max]u8 = undefined;
            try writer.writeCanonicalNumber(try canonicalizeNumber(&buffer, token.bytes));
        },
        .string => {
            const token = try reader.readString(allocator);
            defer token.deinit(allocator);
            try writer.writeText(token.bytes);
        },
        .array => {
            try reader.beginArray();
            try writer.beginArray();
            while (try reader.nextArrayItem()) try canonicalizeValue(reader, writer, allocator);
            try writer.endArray();
        },
        .object => {
            try reader.beginObject();
            try writer.beginMap();
            while (try reader.nextObjectField(allocator)) |key| {
                defer key.deinit(allocator);
                try writer.writeText(key.bytes);
                try canonicalizeValue(reader, writer, allocator);
            }
            try writer.endMap();
        },
        .bytes => unreachable,
    }
}

/// The canonical text of a JSON number token, which must carry the token's exact decimal value (`sameDecimalValue`), in `buffer`
/// or as `text` itself. A token has no type, so there is no `f64` condition: the text already names its value. An integer of up to
/// 15 digits, except `-0`, is its own canonical text. `error.InexactNumber` is a token whose `f64` is infinite or whose canonical
/// text has another value. `text` is a number `Parser.parseNumberSlice` accepted.
fn canonicalizeNumber(buffer: *[float_text_max]u8, text: []const u8) ![]const u8 {
    const is_integer = std.mem.indexOfAny(u8, text, ".eE") == null;
    if (is_integer and text.len <= 15 and !std.mem.eql(u8, text, "-0")) return text;
    const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
    if (!std.math.isFinite(value)) return error.InexactNumber;
    const canonical_text = canonicalNumberText(buffer, value);
    if (!number_text.sameDecimalValue(text, canonical_text)) return error.InexactNumber;
    return canonical_text;
}

pub fn deserialize(comptime T: type, allocator: Allocator, reader: *std.Io.Reader) ParseError!T {
    return deserializeWith(T, allocator, reader, .{}, .{});
}

/// Reader entrypoint that owns the input buffer and returns fully-owned strings.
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

/// Slice entrypoint that still duplicates strings when the caller wants owned data.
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

/// Parses from a stable input slice and may alias unescaped strings directly into that slice.
pub fn parseSliceAliased(comptime T: type, allocator: Allocator, input: []const u8) ParseError!T {
    return parseSliceAliasedWith(T, allocator, input, .{}, .{});
}

/// Slice entrypoint that asks the deserializer to reuse unescaped input bytes when possible.
pub fn parseSliceAliasedWith(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    comptime serde_cfg: anytype,
    comptime read_cfg: anytype,
) ParseError!T {
    var deserializer = try sliceDeserializer(allocator, input, read_cfg);
    defer deserializer.deinit(allocator);
    // The caller's whole configuration applies; only the aliasing is added.
    deserializer.can_borrow_strings = true;
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

/// The most bytes `floatText` writes, for any float type: 25 for an `f64`, 41 for an `f128`.
pub const float_text_max = 64;

/// A finite float as JSON number text: the shortest digits that read back to the same value (what Zig's `std.fmt.float`
/// renders), laid out as ECMAScript's Number::toString does, which RFC 8785 (JCS) takes for JSON: decimal for magnitudes
/// from 1e-6 up to 1e21, otherwise scientific, `d.ddde-7` or `de+21`. A whole number is written without a point
/// (`100`, not `100.0`), so it reads into an integer field as before. It differs from ECMAScript in one case: `-0` is
/// written as `-0`, which reads back as negative zero, where ECMAScript writes `0`. The text is in `buffer`; a value that is
/// not finite is Zig's `nan`/`inf`, which callers refuse before.
pub fn floatText(buffer: *[float_text_max]u8, value: anytype) []const u8 {
    var scientific: [std.fmt.float.min_buffer_size]u8 = undefined;
    const rendered = std.fmt.float.render(&scientific, value, .{}) catch unreachable;
    if (!std.math.isFinite(value)) {
        @memcpy(buffer[0..rendered.len], rendered);
        return buffer[0..rendered.len];
    }
    var digits: [48]u8 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    const negative = rendered[0] == '-';
    if (negative) at = 1;
    while (rendered[at] != 'e') : (at += 1) {
        if (rendered[at] == '.') continue;
        digits[count] = rendered[at];
        count += 1;
    }
    const exponent = std.fmt.parseInt(i32, rendered[at + 1 ..], 10) catch unreachable;
    // `point` digits come before the decimal point.
    const point: i32 = exponent + 1;
    const k: i32 = @intCast(count);
    var length: usize = 0;
    if (negative) {
        buffer[0] = '-';
        length = 1;
    }
    if (k <= point and point <= 21) {
        @memcpy(buffer[length..][0..count], digits[0..count]);
        length += count;
        @memset(buffer[length..][0..@intCast(point - k)], '0');
        length += @intCast(point - k);
    } else if (0 < point and point <= 21) {
        const before: usize = @intCast(point);
        @memcpy(buffer[length..][0..before], digits[0..before]);
        length += before;
        buffer[length] = '.';
        length += 1;
        @memcpy(buffer[length..][0 .. count - before], digits[before..count]);
        length += count - before;
    } else if (-6 < point and point <= 0) {
        @memcpy(buffer[length..][0..2], "0.");
        length += 2;
        @memset(buffer[length..][0..@intCast(-point)], '0');
        length += @intCast(-point);
        @memcpy(buffer[length..][0..count], digits[0..count]);
        length += count;
    } else {
        buffer[length] = digits[0];
        length += 1;
        if (count > 1) {
            buffer[length] = '.';
            length += 1;
            @memcpy(buffer[length..][0 .. count - 1], digits[1..count]);
            length += count - 1;
        }
        buffer[length] = 'e';
        length += 1;
        if (exponent > 0) {
            buffer[length] = '+';
            length += 1;
        }
        length += (std.fmt.bufPrint(buffer[length..], "{d}", .{exponent}) catch unreachable).len;
    }
    return buffer[0..length];
}

/// The most bytes `floatTextPointed` writes.
pub const float_text_pointed_max = float_text_max + 2;

/// `floatText` with `.0` appended when the text has neither a point nor an exponent: `2` is `2.0`, `-0` is `-0.0`,
/// `100000000000000000000` is `100000000000000000000.0`, and `1e+21`, `1.5` and `5e-324` are as `floatText` writes them. A
/// format whose integer and float are different tokens (YAML, TOML, the float of an untagged union in JSON) writes a float
/// with this, so that it reads back as a float. A value that is not finite is Zig's `nan`/`inf`, which callers refuse before.
pub fn floatTextPointed(buffer: *[float_text_pointed_max]u8, value: anytype) []const u8 {
    const text = floatText(buffer[0..float_text_max], value);
    if (std.mem.indexOfAny(u8, text, ".e") != null) return text;
    buffer[text.len] = '.';
    buffer[text.len + 1] = '0';
    return buffer[0 .. text.len + 2];
}

/// The canonical (RFC 8785 §3.2.2.3) text of a finite `f64`: `floatText`, except that a zero is `0` whichever its sign, as ECMAScript
/// writes it. A canonical write and `verifyCanonical` take every number's text from here.
pub fn canonicalNumberText(buffer: *[float_text_max]u8, value: f64) []const u8 {
    if (value == 0) {
        buffer[0] = '0';
        return buffer[0..1];
    }
    return floatText(buffer, value);
}

/// The canonical text of a float of any type, which must be finite. An `f16` and an `f32` widen to `f64` with no change. A
/// `comptime_float` must be held by `f64`. An `f80` or an `f128` must be held by `f64` and its text, read as its own type, must give
/// the value back; else it is `error.InexactNumber`.
fn canonicalFloatText(buffer: *[float_text_max]u8, value: anytype) error{ NonFiniteFloat, InexactNumber }![]const u8 {
    const T = @TypeOf(value);
    if (comptime T != comptime_float) {
        if (!std.math.isFinite(value)) return error.NonFiniteFloat;
    }
    const wide: f64 = @floatCast(value);
    if (comptime T == comptime_float or @bitSizeOf(T) > 64) {
        if (@as(T, wide) != value) return error.InexactNumber;
    }
    const text = canonicalNumberText(buffer, wide);
    // A reader takes an `f80` or an `f128` from the text itself, not through `f64`, so the text must give this value back as that type.
    if (comptime T != comptime_float and @bitSizeOf(T) > 64) {
        const back = float_text.parse(T, text) catch return error.InexactNumber;
        if (back != value) return error.InexactNumber;
    }
    return text;
}

/// The integer rule of a canonical write: an integer is written only when an `f64` holds it exactly (RFC 8785 §3.1) and its
/// canonical text, read back as an integer, is the same integer. Up to 2^53 in magnitude both hold with no work and the text is the
/// integer's own digits, which this returns as null. Above it, the integer goes to `f64` and back, and its digits are compared by
/// decimal value with the canonical text of that `f64`, which is what is written (in `buffer`): 2^54 is `18014398509481984` and 10^21
/// is `1e+21`, while 2^60 (its text names another integer) and 10^30 (`f64` does not hold it) are `error.InexactNumber`. A comptime
/// integer beyond what `u128` and `i128` hold is `error.InexactNumber` too: its text would have to be 17 digits or fewer times
/// 10^22 or more, which `f64` does not hold above 2^128.
fn canonicalIntegerText(buffer: *[float_text_max]u8, value: anytype) error{InexactNumber}!?[]const u8 {
    const T = @TypeOf(value);
    if (comptime T == comptime_int) {
        if (value > std.math.maxInt(u128) or value < std.math.minInt(i128)) return error.InexactNumber;
        return canonicalIntegerText(buffer, if (value < 0) @as(i128, value) else @as(u128, value));
    }
    if (comptime @typeInfo(T).int.bits > 128) {
        // Beyond 128 bits the value must fit `u128` or `i128` to pass, as a comptime integer does.
        if (value < 0) return canonicalIntegerText(buffer, std.math.cast(i128, value) orelse return error.InexactNumber);
        return canonicalIntegerText(buffer, std.math.cast(u128, value) orelse return error.InexactNumber);
    }
    const signed = @typeInfo(T).int.signedness == .signed;
    const negative = signed and value < 0;
    const magnitude: u128 = if (signed) @abs(value) else value;
    if (magnitude <= 1 << 53) return null;
    const rounded: f64 = @floatFromInt(magnitude);
    if (rounded >= 0x1p128 or @as(u128, @intFromFloat(rounded)) != magnitude) return error.InexactNumber;
    var digits: [40]u8 = undefined;
    const written = std.fmt.bufPrint(&digits, "{d}", .{magnitude}) catch unreachable;
    if (!number_text.sameDecimalValue(canonicalNumberText(buffer, rounded), written)) return error.InexactNumber;
    return canonicalNumberText(buffer, if (negative) -rounded else rounded);
}

/// An integer as a canonical write puts it out; see `canonicalIntegerText`.
fn writeCanonicalInteger(writer: *std.Io.Writer, value: anytype) !void {
    var buffer: [float_text_max]u8 = undefined;
    if (try canonicalIntegerText(&buffer, value)) |text| try writer.writeAll(text) else try writer.print("{}", .{value});
}

/// Checks that `bytes` is one JSON text in canonical form (RFC 8785): exactly the bytes that a canonical write puts out. It
/// allocates nothing and keeps a stack of 128 containers, so a host with no heap can run it; its time is one pass over the text.
///
/// The text has no whitespace; its strings are valid UTF-8 with only the escapes the writer uses; its numbers are the canonical
/// text of their `f64` (`canonicalNumberText`); the keys of each object are in strictly rising `meta.utf16Order`. Text that
/// is not JSON gets the reader's errors (`error.UnexpectedToken`, `error.InvalidNumber`, `error.InvalidUtf8`,
/// `error.JsonNestingTooDeep` and the others). JSON that is not canonical is `error.NonCanonicalJson`, a repeated key is
/// `error.DuplicateField`, and a number that is infinite as an `f64` is `error.InexactNumber`.
pub fn verifyCanonical(bytes: []const u8) !void {
    // A read takes a byte order mark, and the canonical form has none.
    if (std.mem.startsWith(u8, bytes, byte_order_mark)) return error.NonCanonicalJson;
    return verifyCanonicalAt(bytes, 0);
}

const byte_order_mark = "\xef\xbb\xbf";

/// `verifyCanonical` for a text that a write puts inside `outer` containers, which its own nesting adds to.
fn verifyCanonicalAt(bytes: []const u8, outer: usize) !void {
    const Level = struct { object: bool, first: bool, key: []const u8 };
    var parser: Parser = .{ .input = bytes };
    var stack: [meta.max_nesting]Level = undefined;
    var depth: usize = 0;
    value: while (true) {
        const c = parser.peek() orelse return error.UnexpectedEndOfInput;
        switch (c) {
            '"' => try parser.skipStringCanonical(),
            '{', '[' => {
                _ = parser.consume();
                const object = c == '{';
                if (depth + outer >= stack.len) return error.JsonNestingTooDeep;
                if (parser.peek() != (if (object) @as(u8, '}') else ']')) {
                    stack[depth] = .{ .object = object, .first = true, .key = &.{} };
                    depth += 1;
                    if (object) try parser.canonicalMember(&stack[depth - 1]);
                    continue :value;
                }
                _ = parser.consume();
            },
            't' => try parser.consumeLiteral("true"),
            'f' => try parser.consumeLiteral("false"),
            'n' => try parser.consumeLiteral("null"),
            '-', '0'...'9' => try parser.skipNumberCanonical(),
            ' ', '\t', '\n', '\r' => return error.NonCanonicalJson,
            else => return error.UnexpectedToken,
        }
        // The value is complete: the containers it ends close, and a comma starts the next member of the one left.
        while (true) {
            if (depth == 0) {
                const rest = parser.peek() orelse return;
                return if (isJsonSpace(rest)) error.NonCanonicalJson else error.TrailingCharacters;
            }
            const frame = &stack[depth - 1];
            const next = parser.consume() orelse return error.UnexpectedEndOfInput;
            if (next == ',') {
                if (frame.object) try parser.canonicalMember(frame);
                continue :value;
            }
            if (next != (if (frame.object) @as(u8, '}') else ']')) return if (isJsonSpace(next)) error.NonCanonicalJson else error.UnexpectedToken;
            depth -= 1;
        }
    }
}

/// `verifyCanonical` as a bool.
pub fn isCanonical(bytes: []const u8) bool {
    verifyCanonical(bytes) catch return false;
    return true;
}

fn isJsonSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// How two string literals (quotes included) order by the UTF-16 code units of their decoded text (`meta.utf16Order`).
fn utf16KeyOrder(a: []const u8, b: []const u8) std.math.Order {
    if (std.mem.indexOfScalar(u8, a, '\\') == null and std.mem.indexOfScalar(u8, b, '\\') == null) return meta.utf16Order(a[1 .. a.len - 1], b[1 .. b.len - 1]);
    var x: KeyBytes = .{ .raw = a };
    var y: KeyBytes = .{ .raw = b };
    while (true) {
        const p = x.next() orelse return if (y.next() == null) .eq else .lt;
        const q = y.next() orelse return .gt;
        if (p != q) return std.math.order(meta.utf16Rank(p), meta.utf16Rank(q));
    }
}

/// How the string literal `raw` (quotes included) orders against the text `name`, by UTF-16 code units.
fn utf16KeyOrderName(raw: []const u8, name: []const u8) std.math.Order {
    var x: KeyBytes = .{ .raw = raw };
    for (name) |byte| {
        const p = x.next() orelse return .lt;
        if (p != byte) return std.math.order(meta.utf16Rank(p), meta.utf16Rank(byte));
    }
    return if (x.next() == null) .eq else .gt;
}

/// The integer of a JSON number's text, for an integer field: an integer token is parsed as it is, and a token with a
/// fraction or an exponent is a whole number when its exact decimal value is one (`2.0`, `1e2`, `12300e-2`), decided on
/// the digits and never on a binary value (`number_text.zig`). `text` is a number `parseNumberSlice` accepted.
fn intFromNumberText(comptime T: type, is_float: bool, text: []const u8) !T {
    if (@typeInfo(T) != .int and @typeInfo(T) != .comptime_int) @compileError("readInt reads an integer, not " ++ @typeName(T));
    if (is_float) {
        const negative = text[0] == '-';
        const unsigned = if (negative) text[1..] else text;
        return switch (@typeInfo(T)) {
            .comptime_int => try number_text.integerFromDecimal(i128, negative, unsigned),
            .int => try number_text.integerFromDecimal(T, negative, unsigned),
            else => unreachable,
        };
    }
    return switch (@typeInfo(T)) {
        .comptime_int => std.fmt.parseInt(i128, text, 10) catch return error.InvalidNumber,
        .int => std.fmt.parseInt(T, text, 10) catch |err| switch (err) {
            error.Overflow => error.IntegerOverflow,
            error.InvalidCharacter => error.InvalidNumber,
        },
        else => unreachable,
    };
}

/// The integer of a text that holds one JSON number (RFC 8259 §6) and nothing else, as `intFromNumberText` reads that number.
fn intFromText(comptime T: type, text: []const u8) !T {
    var parser: Parser = .{ .input = text };
    const parsed = parser.parseNumberSlice() catch return error.InvalidNumber;
    if (parser.index != text.len) return error.InvalidNumber;
    return intFromNumberText(T, parsed.is_float, parsed.slice);
}

/// The base64 encoder of a bytes encoding that is one.
fn base64Encoder(comptime encoding: BytesEncoding) std.base64.Base64Encoder {
    return switch (encoding) {
        .base64 => std.base64.standard.Encoder,
        .base64url => std.base64.url_safe_no_pad.Encoder,
        .string, .list => @compileError("not base64: " ++ @tagName(encoding)),
    };
}

/// The one decoder of base64 text: the two alphabets differ only in `+/` against `-_`, so each character has one meaning. It
/// takes no padding, which `unpadded` cuts off.
const base64_decoder: std.base64.Base64Decoder = blk: {
    @setEvalBranchQuota(10_000);
    var decoder = std.base64.Base64Decoder.init(std.base64.standard_alphabet_chars, null);
    const url = std.base64.Base64Decoder.init(std.base64.url_safe_alphabet_chars, null);
    for ("-_") |c| {
        decoder.char_to_index[c] = url.char_to_index[c];
        for (&decoder.fast_char_to_index, &url.fast_char_to_index) |*table, *from| table[c] = from[c];
    }
    break :blk decoder;
};

/// How many `=` end a text of `len` characters whose last two are `tail`: none, or as many as fill its last group of four.
fn paddingOf(len: usize, tail: [2]u8) error{InvalidBytes}!usize {
    if (tail[1] != '=') return 0;
    if (len % 4 != 0) return error.InvalidBytes;
    return if (tail[0] == '=') 2 else 1;
}

/// `text` without its padding.
fn unpadded(text: []const u8) error{InvalidBytes}![]const u8 {
    // A shorter text has no padding, and the decoder refuses a character alone.
    if (text.len < 2) return text;
    return text[0 .. text.len - try paddingOf(text.len, text[text.len - 2 ..][0..2].*)];
}

/// Writes `value` as an array of integers, with `separator` between them.
pub fn writeByteArray(writer: *std.Io.Writer, value: []const u8, comptime separator: []const u8) !void {
    try writer.writeByte('[');
    for (value, 0..) |byte, index| {
        if (index != 0) try writer.writeAll(separator);
        try writer.print("{}", .{byte});
    }
    try writer.writeByte(']');
}

/// The length of the compact array `writeByteArray` writes.
fn byteArrayLen(value: []const u8) usize {
    var len: usize = 2 + value.len -| 1;
    for (value) |byte| len += if (byte >= 100) 3 else if (byte >= 10) @as(usize, 2) else 1;
    return len;
}

/// Writes bytes as `encoding` says. The raw-string encoding is exact only for UTF-8, so
/// any other bytes would write invalid JSON and are refused.
pub fn writeBytesText(writer: *std.Io.Writer, comptime encoding: BytesEncoding, value: []const u8) !void {
    switch (encoding) {
        .string => {
            if (!bulk.validUtf8(value)) return error.InvalidUtf8;
            try writeQuoted(writer, value);
        },
        .base64, .base64url => {
            try writer.writeByte('"');
            var at: usize = 0;
            while (true) {
                writer.end += encodeSome(encoding, writer.buffer[writer.end..], value, &at);
                if (at == value.len) break;
                // No room for the next group: it goes through `writeAll`, which drains the writer.
                var group: [4]u8 = undefined;
                const taken = @min(3, value.len - at);
                try writer.writeAll(base64Encoder(encoding).encode(&group, value[at..][0..taken]));
                at += taken;
            }
            try writer.writeByte('"');
        },
        .list => try writeByteArray(writer, value, ","),
    }
}

/// Puts `value` from `at.*` into `out` as base64: the groups of three bytes that fit, and the shorter last one
/// when that fits too. It moves `at` past what went in and returns the bytes of `out` it filled. A whole write
/// and a write in windows both encode through this.
fn encodeSome(comptime encoding: BytesEncoding, out: []u8, value: []const u8, at: *usize) usize {
    const encoder = base64Encoder(encoding);
    const groups = @min((value.len - at.*) / 3, out.len / 4);
    var end = encoder.encode(out, value[at.*..][0 .. groups * 3]).len;
    at.* += groups * 3;
    const last = value.len - at.*;
    if (last != 0 and last < 3 and out.len - end >= encoder.calcSize(last)) {
        end += encoder.encode(out[end..], value[at.*..]).len;
        at.* = value.len;
    }
    return end;
}

/// A string literal written in pieces into the fixed writer `w`: as much of `value` as fits goes in, and
/// `error.WindowFull` says there is more, with `state` saying where to go on. A window needs 6 bytes to take
/// a step (an escape is up to six bytes). The text is checked as UTF-8 once, before the first byte, unless trusted.
pub fn writeEscapedPart(w: *std.Io.Writer, value: []const u8, state: *typed.TextState, trusted: bool) !void {
    if (!state.started) {
        if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;
        if (w.buffer.len == w.end) return error.WindowFull;
        w.buffer[w.end] = '"';
        w.end += 1;
        state.started = true;
    }
    bulk.escapeSome(w, value, &state.at);
    if (state.at < value.len or w.buffer.len == w.end) return error.WindowFull;
    w.buffer[w.end] = '"';
    w.end += 1;
}

/// Bytes as `encoding` says, in pieces; see `writeEscapedPart`. Base64 goes in groups of three bytes and a list item by item.
/// With `trusted`, bytes written as a string are not checked as UTF-8.
pub fn writeBytesPart(w: *std.Io.Writer, comptime encoding: BytesEncoding, value: []const u8, state: *typed.TextState, trusted: bool) !void {
    switch (encoding) {
        .string => return writeEscapedPart(w, value, state, trusted),
        .base64, .base64url => {},
        .list => return writeByteArrayPart(w, value, state),
    }
    if (!state.started) {
        if (w.buffer.len == w.end) return error.WindowFull;
        w.buffer[w.end] = '"';
        w.end += 1;
        state.started = true;
    }
    w.end += encodeSome(encoding, w.buffer[w.end..], value, &state.at);
    if (state.at < value.len or w.buffer.len == w.end) return error.WindowFull;
    w.buffer[w.end] = '"';
    w.end += 1;
}

/// `writeByteArray` in pieces, compact: `state.at` items are written.
fn writeByteArrayPart(w: *std.Io.Writer, value: []const u8, state: *typed.TextState) !void {
    if (!state.started) {
        if (w.buffer.len == w.end) return error.WindowFull;
        w.buffer[w.end] = '[';
        w.end += 1;
        state.started = true;
    }
    while (state.at < value.len) {
        var item: [4]u8 = undefined;
        const comma: usize = @intFromBool(state.at != 0);
        item[0] = ',';
        const len = comma + std.fmt.printInt(item[comma..], value[state.at], 10, .lower, .{});
        if (w.buffer.len - w.end < len) return error.WindowFull;
        @memcpy(w.buffer[w.end..][0..len], item[0..len]);
        w.end += len;
        state.at += 1;
    }
    if (w.buffer.len == w.end) return error.WindowFull;
    w.buffer[w.end] = ']';
    w.end += 1;
}

fn readLimitFlag(cfg: anytype, comptime name: []const u8, default: bool) bool {
    if (comptime meta.hasField(@TypeOf(cfg), name)) return @field(cfg, name);
    return default;
}

/// A JSON string for `value`, checked for UTF-8 unless the caller says it is known to be valid.
fn writeStringText(writer: *std.Io.Writer, value: []const u8, trusted: bool) !void {
    if (trusted) try writeQuoted(writer, value) else try writeEscapedString(writer, value);
}

pub fn writeEscapedString(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (!bulk.validUtf8(bytes)) return error.InvalidUtf8;
    try writeQuoted(writer, bytes);
}

/// Counts the scans of `escapedLen` in a test build, to show a write does not measure text it has no limit for.
var escape_scans: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// The bytes the JSON string literal of `value` takes between its quotes: the text, and the extra of each escape.
fn escapedLen(value: []const u8) usize {
    if (builtin.is_test) escape_scans += 1;
    var total = value.len;
    var at: usize = 0;
    while (true) {
        at = bulk.findStringSpecial(value, at);
        if (at >= value.len) return total;
        var escape: [6]u8 = undefined;
        total += bulk.escapeInto(&escape, value[at]) - 1;
        at += 1;
    }
}

/// A string literal for text already known to be UTF-8.
fn writeQuoted(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.writeByte('"');
    try bulk.writeEscaped(writer, bytes);
    try writer.writeByte('"');
}

/// The string literal of a name known when the code is compiled, a field name or an enum name: escaped then, so writing it
/// is one copy.
fn quotedName(comptime name: []const u8) []const u8 {
    const literal = comptime blk: {
        var buffer: [2 + 6 * name.len]u8 = undefined;
        buffer[0] = '"';
        var len: usize = 1;
        for (name) |c| {
            if (c == '"' or c == '\\' or c < 0x20) {
                len += bulk.escapeInto(buffer[len..][0..6], c);
            } else {
                buffer[len] = c;
                len += 1;
            }
        }
        buffer[len] = '"';
        len += 1;
        var exact: [len]u8 = undefined;
        @memcpy(&exact, buffer[0..len]);
        break :blk exact;
    };
    return &literal;
}

/// A member of an extras object being written: its key literal and value text, and where the next member starts.
const ExtraMember = struct { key: []const u8, value: []const u8, next: usize };

/// Where a write is in an extras object: `pos` is where the next member starts, or the end of `bytes` when there is none.
const ExtrasText = struct {
    bytes: []const u8,
    pos: usize,
};

/// The cursor at the first member of `text`, which a check of JSON has passed: `error.UnexpectedToken` when it is no object.
fn openExtras(text: []const u8) !ExtrasText {
    var parser: Parser = .{ .input = text };
    parser.skipWhitespace();
    if (parser.consume() != '{') return error.UnexpectedToken;
    return .{ .bytes = text, .pos = parser.index };
}

/// The member at the cursor, or null when the object has no more.
fn peekExtra(cursor: *const ExtrasText) !?ExtraMember {
    if (cursor.pos >= cursor.bytes.len) return null;
    var parser: Parser = .{ .input = cursor.bytes, .index = cursor.pos };
    parser.skipWhitespace();
    if (parser.peek() == '}') return null;
    const key_start = parser.index;
    try parser.skipStringTrusted();
    const key = cursor.bytes[key_start..parser.index];
    parser.skipWhitespace();
    if (parser.consume() != ':') return error.UnexpectedToken;
    parser.skipWhitespace();
    const value_start = parser.index;
    try parser.skipValueTrusted(0);
    const value = cursor.bytes[value_start..parser.index];
    parser.skipWhitespace();
    const next: usize = switch (parser.consume() orelse return error.UnexpectedEndOfInput) {
        ',' => parser.index,
        '}' => cursor.bytes.len,
        else => return error.UnexpectedToken,
    };
    return .{ .key = key, .value = value, .next = next };
}

/// Refuses the literal `key` of an extras member that is a declared member's name.
fn refuseDeclared(key: []const u8, comptime declared: []const meta.FieldKey) error{DuplicateField}!void {
    inline for (declared) |field| {
        switch (field) {
            .text => |name| if (rawKeyIs(key, name)) return error.DuplicateField,
            .integer => {},
        }
    }
}

/// Checks the extras of a struct as a write of it does, for what keeps the bytes (`wire.toWire`): the object `text` inside
/// `depth` open containers, those around the struct's own, and `declared`, the keys of its members. No text is no member.
pub fn verifyExtras(text: []const u8, depth: usize, comptime declared: []const meta.FieldKey) !void {
    if (text.len == 0) return;
    try verifyText(text, depth);
    var cursor = try openExtras(text);
    while (try peekExtra(&cursor)) |member| {
        try refuseDeclared(member.key, declared);
        cursor.pos = member.next;
    }
}

/// One member collected for an extras field: its key in `extra_keys`, its value in the input.
const ExtraEntry = struct { key_start: usize, key_len: usize, value_start: usize, value_end: usize };

/// A member name the deserializer has read: the string literal, quotes included, and whether it has an escape, found once
/// when it is recorded.
pub const RecordedKey = struct { literal: []const u8, escaped: bool };

/// The most a read keeps of a fixed buffer while it checks one item of `n` bytes: the name of each member it records for the repeat
/// check (`RecordedKey`; a member takes four bytes at least, so `n / 4 + 1` of them), and the strings it decodes, an escaped string or
/// member name. The decoded strings are at most `n` bytes in all, since each is no longer than its escaped text and those do not overlap
/// in the item, and they are a sum and not the largest: a member name is decoded before its record is added, so once the records
/// grow past it, freeing the name does not give its bytes back.
pub fn itemScratch(comptime n: u64) u64 {
    return sizing.growth(n / 4 + 1, @sizeOf(RecordedKey), @alignOf(RecordedKey)) + n;
}

/// The most a validator takes of a fixed buffer when it reads one item of `n` bytes with `pullReader(allocator, bytes, cfg)`: the reader's
/// own object, which is large (the container stack), and `itemScratch`.
pub fn pullReaderScratch(comptime cfg: anytype, comptime n: u64) u64 {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const object = @sizeOf(JsonDeserializer(@TypeOf(cfg))) + @alignOf(JsonDeserializer(@TypeOf(cfg))) - 1;
    return object + itemScratch(n);
}

fn recordedKey(literal: []const u8) RecordedKey {
    return .{ .literal = literal, .escaped = std.mem.indexOfScalar(u8, literal, '\\') != null };
}

/// How two recorded names order by their decoded text, so `a` and `\u0061` are one name.
fn recordedOrder(a: RecordedKey, b: RecordedKey) std.math.Order {
    if (!a.escaped and !b.escaped) return std.mem.order(u8, a.literal[1 .. a.literal.len - 1], b.literal[1 .. b.literal.len - 1]);
    return keyOrder(a.literal, b.literal);
}

/// The decoded bytes of a string literal that is known to be valid, one at a time.
const KeyBytes = struct {
    raw: []const u8,
    at: usize = 1,
    /// What is left of a code point's UTF-8 after the byte `next` has returned.
    rest: [4]u8 = undefined,
    rest_at: usize = 0,
    rest_len: usize = 0,

    fn next(self: *KeyBytes) ?u8 {
        if (self.rest_at < self.rest_len) {
            defer self.rest_at += 1;
            return self.rest[self.rest_at];
        }
        if (self.at + 1 >= self.raw.len) return null;
        const c = self.raw[self.at];
        self.at += 1;
        if (c != '\\') return c;
        const escape = self.raw[self.at];
        self.at += 1;
        switch (escape) {
            '"', '\\', '/' => return escape,
            'b' => return 0x08,
            'f' => return 0x0c,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'u' => {
                var scan: Parser = .{ .input = self.raw, .index = self.at };
                const first = scan.parseHex4() catch return null;
                var code: u21 = first;
                if (std.unicode.utf16IsHighSurrogate(first)) {
                    scan.index += 2; // the `\u` of the low half
                    const second = scan.parseHex4() catch return null;
                    code = std.unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch return null;
                }
                self.at = scan.index;
                self.rest_len = std.unicode.utf8Encode(code, &self.rest) catch return null;
                self.rest_at = 1;
                return self.rest[0];
            },
            else => return null,
        }
    }
};

/// How two string literals (quotes included) order by their decoded bytes: `.eq` when they decode to the same text, however
/// they are spelled. `recordedOrder` compares the literals without an escape as they are.
fn keyOrder(a: []const u8, b: []const u8) std.math.Order {
    var x: KeyBytes = .{ .raw = a };
    var y: KeyBytes = .{ .raw = b };
    while (true) {
        const p = x.next() orelse return if (y.next() == null) .eq else .lt;
        const q = y.next() orelse return .gt;
        if (p != q) return std.math.order(p, q);
    }
}

/// Whether the string literal `raw` (quotes included) decodes to `name`.
fn rawKeyIs(raw: []const u8, name: []const u8) bool {
    var decoded: KeyBytes = .{ .raw = raw };
    for (name) |byte| if (decoded.next() != byte) return false;
    return decoded.next() == null;
}

/// Parses a number literal as a float. A literal too large for `T` would round to infinity, which
/// JSON has no way to write and no field means, so it is `error.FloatOutOfRange`. One too small
/// rounds to zero or a subnormal, a loss of precision RFC 8259 §6 leaves to the implementation.
fn parseFiniteFloat(comptime T: type, slice: []const u8) error{ InvalidNumber, FloatOutOfRange }!T {
    const value = float_text.parsePlain(T, slice) catch return error.InvalidNumber;
    if (std.math.isInf(value)) return error.FloatOutOfRange;
    return value;
}

fn effectiveBorrowStrings(cfg: anytype) bool {
    if (comptime meta.hasField(@TypeOf(cfg), "borrow_strings")) return cfg.borrow_strings;
    return false;
}

/// Checks, without allocating, that `text` is exactly one JSON value (whitespace around it allowed)
/// that the writer may put out as it is inside `depth` open containers: well-formed, strings valid, nesting within 128
/// with those around it. A repeated member name is not looked for: that needs an allocation.
pub fn verifyText(text: []const u8, depth: usize) !void {
    var parser: Parser = .{ .input = text, .checked = true };
    try parser.skipValueTrusted(depth);
    parser.skipWhitespace();
    if (parser.index != text.len) return error.TrailingCharacters;
}

// The typed layer uses this to branch for optionals, enums, and skipping.
fn peekValueKind(parser: *Parser) !ValueKind {
    parser.skipWhitespace();
    return switch (parser.peek() orelse return error.UnexpectedEndOfInput) {
        'n' => .null,
        't', 'f' => .bool,
        '-', '0'...'9' => .number,
        '"' => .string,
        '[' => .array,
        '{' => .object,
        else => error.UnexpectedToken,
    };
}

/// Integer or float, by the number token's form; null when the token is malformed.
fn numberKind(parser: *Parser) ?diagnostic_mod.Kind {
    const number = parser.parseNumberSlice() catch return null;
    if (number.is_float) return .float;
    return .integer;
}

/// `kind` when the literal `text` is spelled out; null otherwise.
fn literalKind(parser: *Parser, comptime text: []const u8, kind: diagnostic_mod.Kind) ?diagnostic_mod.Kind {
    parser.consumeLiteral(text) catch return null;
    return kind;
}

const Parser = struct {
    input: []const u8,
    index: usize = 0,
    max_string_len: usize = std.math.maxInt(usize),
    /// Text is not checked for UTF-8; see `ReadConfig.trusted_text`.
    trusted_text: bool = false,
    /// `skipValueTrusted` checks the strings it steps over (escapes, control characters, UTF-8).
    checked: bool = false,

    const NumberSlice = struct {
        slice: []const u8,
        is_float: bool,
    };

    /// What reading a base64 string adds to a string's errors.
    const BytesError = Error || error{InvalidBytes};

    pub const Error = Allocator.Error || error{
        UnexpectedEndOfInput,
        UnexpectedToken,
        TrailingCharacters,
        InvalidNumber,
        InvalidStringEscape,
        InvalidUnicodeEscape,
        InvalidUnicodeSurrogate,
        InvalidStringCharacter,
        InvalidUtf8,
        FloatOutOfRange,
        StringTooLong,
        JsonNestingTooDeep,
        DuplicateField,
    };

    // Shared token parser for both direct typed reads and recursive skipping.
    fn parseNumberToken(self: *Parser) Error!Number {
        const parsed = try self.parseNumberSlice();
        if (parsed.is_float) {
            return .{ .float = try parseFiniteFloat(f64, parsed.slice) };
        }
        return .{ .integer = std.fmt.parseInt(i128, parsed.slice, 10) catch return error.InvalidNumber };
    }

    fn parseNumberSlice(self: *Parser) Error!NumberSlice {
        const start = self.index;
        var is_float = false;

        if (self.peek() == '-') _ = self.consume();

        const first_digit = self.peek() orelse return error.UnexpectedEndOfInput;
        switch (first_digit) {
            '0' => _ = self.consume(),
            '1'...'9' => {
                _ = self.consume();
                while (self.peek()) |c| {
                    if (!std.ascii.isDigit(c)) break;
                    _ = self.consume();
                }
            },
            else => return error.InvalidNumber,
        }

        if (self.peek() == '.') {
            is_float = true;
            _ = self.consume();
            const first_fraction = self.peek() orelse return error.InvalidNumber;
            if (!std.ascii.isDigit(first_fraction)) return error.InvalidNumber;
            while (self.peek()) |c| {
                if (!std.ascii.isDigit(c)) break;
                _ = self.consume();
            }
        }

        if (self.peek()) |c| {
            if (c == 'e' or c == 'E') {
                is_float = true;
                _ = self.consume();
                if (self.peek()) |sign| {
                    if (sign == '+' or sign == '-') _ = self.consume();
                } else return error.InvalidNumber;

                const first_exp = self.peek() orelse return error.InvalidNumber;
                if (!std.ascii.isDigit(first_exp)) return error.InvalidNumber;
                while (self.peek()) |digit| {
                    if (!std.ascii.isDigit(digit)) break;
                    _ = self.consume();
                }
            }
        }

        return .{
            .slice = self.input[start..self.index],
            .is_float = is_float,
        };
    }

    /// A string's raw bytes between escapes must be UTF-8. Each run is checked alone, which is
    /// enough: an escape is ASCII, so no code point spans two runs. A run the scan saw no byte of
    /// 0x80 or above in (`high`, from `scanString`) is ASCII and needs no check.
    fn validUtf8(self: *const Parser, bytes: []const u8, high: bool) Error![]const u8 {
        if (high and !self.trusted_text and !bulk.validUtf8(bytes)) return error.InvalidUtf8;
        return bytes;
    }

    /// Moves to the next byte a string cannot hold as it is, setting `high` if a byte on the way is 0x80 or above.
    fn scanString(self: *Parser, high: *bool) void {
        self.index = bulk.findStringSpecialNotingHigh(self.input, self.index, high);
    }

    // Plain strings borrow from the input; an escaped string is measured first and written once into an
    // exact allocation: the walk below runs twice over it, to count (and check) and to write.
    fn parseStringToken(self: *Parser, allocator: Allocator) Error!StringToken {
        const token = try self.parseStringTokenUnbounded(allocator);
        if (token.bytes.len > self.max_string_len) {
            token.deinit(allocator);
            return error.StringTooLong;
        }
        return token;
    }

    /// Reads up to the first escape or the closing quote of the string at `self.index` (after its opening
    /// quote): the input's own bytes if it has no escape, else null with `self.index` where the string began.
    fn plainString(self: *Parser) Error!?[]const u8 {
        const start = self.index;
        var high = false;
        while (true) {
            self.scanString(&high);
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (c) {
                '"' => return try self.validUtf8(self.input[start .. self.index - 1], high),
                '\\' => {
                    self.index = start;
                    return null;
                },
                0...31 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    fn parseStringTokenUnbounded(self: *Parser, allocator: Allocator) Error!StringToken {
        if (self.consume() != '"') return error.UnexpectedToken;
        if (try self.plainString()) |plain| return .{ .bytes = plain, .allocated = false };

        const start = self.index;
        var measure: Measure = .{ .max = self.max_string_len };
        try self.walkString(&measure);
        const end = self.index;
        self.index = start;
        const buffer = try allocator.alloc(u8, measure.len);
        errdefer allocator.free(buffer);
        var write: Write = .{ .dest = buffer };
        try self.walkString(&write);
        std.debug.assert(self.index == end);
        return .{ .bytes = buffer, .allocated = true };
    }

    /// The text of a string with no allocation to measure it: how long it is, checked against `max`, and its last two bytes.
    const Measure = struct {
        max: usize,
        len: usize = 0,
        tail: [2]u8 = .{ 0, 0 },
        const checks = true;

        fn put(self: *Measure, bytes: []const u8) Error!void {
            self.len += bytes.len;
            if (self.len > self.max) return error.StringTooLong;
            if (bytes.len >= 2) {
                self.tail = .{ bytes[bytes.len - 2], bytes[bytes.len - 1] };
            } else if (bytes.len == 1) {
                self.tail = .{ self.tail[1], bytes[0] };
            }
        }
    };

    /// The text of a string into the exact buffer `Measure` sized.
    const Write = struct {
        dest: []u8,
        at: usize = 0,
        const checks = false;

        fn put(self: *Write, bytes: []const u8) Error!void {
            @memcpy(self.dest[self.at..][0..bytes.len], bytes);
            self.at += bytes.len;
        }
    };

    /// Walks the string at `self.index` (after its opening quote) to its closing quote, giving each run of
    /// plain bytes and each escape's UTF-8 bytes to `out.put`, in order. With `Out.checks` it also checks
    /// every run is UTF-8 and a control character is refused; the pass that writes runs after one that checked.
    fn walkString(self: *Parser, out: anytype) !void {
        const Out = @typeInfo(@TypeOf(out)).pointer.child;
        var run_start = self.index;
        var high = false;
        while (true) {
            self.scanString(&high);
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (c) {
                '"', '\\' => {
                    const run = self.input[run_start .. self.index - 1];
                    try out.put(if (Out.checks) try self.validUtf8(run, high) else run);
                    if (c == '"') return;
                    var bytes: [4]u8 = undefined;
                    const length = try self.escapeBytes(&bytes);
                    try out.put(bytes[0..length]);
                    run_start = self.index;
                    high = false;
                },
                0...31 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    /// A string that holds base64 without padding or with it, decoded into an exact allocation. One with no
    /// escape is decoded from the input itself; one with escapes is measured, then unescaped through a
    /// small buffer into the decoder, so the token is never built.
    fn parseBytesToken(self: *Parser, allocator: Allocator, codec: *const std.base64.Base64Decoder) BytesError!StringToken {
        if (self.consume() != '"') return error.UnexpectedToken;
        if (try self.plainString()) |plain| {
            if (plain.len > self.max_string_len) return error.StringTooLong;
            const data = try unpadded(plain);
            const length = codec.calcSizeForSlice(data) catch return error.InvalidBytes;
            const buffer = try allocator.alloc(u8, length);
            errdefer allocator.free(buffer);
            codec.decode(buffer, data) catch return error.InvalidBytes;
            return .{ .bytes = buffer, .allocated = true };
        }

        const start = self.index;
        var measure: Measure = .{ .max = self.max_string_len };
        try self.walkString(&measure);
        const end = self.index;
        self.index = start;
        const data_len = measure.len - try paddingOf(measure.len, measure.tail);
        const length = codec.calcSizeUpperBound(data_len) catch return error.InvalidBytes;
        const buffer = try allocator.alloc(u8, length);
        errdefer allocator.free(buffer);
        var write: DecodeBase64 = .{ .codec = codec, .dest = buffer, .left = data_len };
        try self.walkString(&write);
        try write.finish();
        std.debug.assert(self.index == end);
        return .{ .bytes = buffer, .allocated = true };
    }

    /// The text of a base64 string, decoded as it is unescaped: a chunk of 256 characters (a multiple of four, so
    /// each decodes on its own) at a time into the exact buffer `Measure` sized.
    const DecodeBase64 = struct {
        codec: *const std.base64.Base64Decoder,
        dest: []u8,
        /// The characters of the text before its padding.
        left: usize,
        at: usize = 0,
        chunk: [256]u8 = undefined,
        filled: usize = 0,
        const checks = false;

        fn put(self: *DecodeBase64, bytes: []const u8) BytesError!void {
            var rest = bytes[0..@min(bytes.len, self.left)];
            self.left -= rest.len;
            while (rest.len != 0) {
                const take = @min(rest.len, self.chunk.len - self.filled);
                @memcpy(self.chunk[self.filled..][0..take], rest[0..take]);
                self.filled += take;
                rest = rest[take..];
                if (self.filled == self.chunk.len) try self.flush();
            }
        }

        fn finish(self: *DecodeBase64) BytesError!void {
            if (self.filled != 0) try self.flush();
            if (self.at != self.dest.len) return error.InvalidBytes;
        }

        fn flush(self: *DecodeBase64) BytesError!void {
            const text = self.chunk[0..self.filled];
            self.filled = 0;
            const length = self.codec.calcSizeForSlice(text) catch return error.InvalidBytes;
            self.codec.decode(self.dest[self.at..][0..length], text) catch return error.InvalidBytes;
            self.at += length;
        }
    };

    /// The UTF-8 bytes of the escape after a backslash (up to four), which is consumed.
    fn escapeBytes(self: *Parser, out: *[4]u8) Error!usize {
        const escape = self.consume() orelse return error.UnexpectedEndOfInput;
        switch (escape) {
            '"', '\\', '/' => out[0] = escape,
            'b' => out[0] = '\x08',
            'f' => out[0] = '\x0c',
            'n' => out[0] = '\n',
            'r' => out[0] = '\r',
            't' => out[0] = '\t',
            'u' => return self.unicodeEscapeBytes(out),
            else => return error.InvalidStringEscape,
        }
        return 1;
    }

    fn unicodeEscapeBytes(self: *Parser, out: *[4]u8) Error!usize {
        const codepoint = try self.unicodeEscape();
        return std.unicode.utf8Encode(codepoint, out) catch unreachable;
    }

    /// The code point of the `\u` escape whose `u` was just consumed: a surrogate pair is read whole, and a lone half is refused.
    fn unicodeEscape(self: *Parser) Error!u21 {
        const first = try self.parseHex4();
        var codepoint: u21 = first;

        if (std.unicode.utf16IsHighSurrogate(first)) {
            if (self.consume() != '\\' or self.consume() != 'u') return error.InvalidUnicodeSurrogate;
            const second = try self.parseHex4();
            // The decode refuses a second half that is not a low surrogate.
            codepoint = std.unicode.utf16DecodeSurrogatePair(&[_]u16{ first, second }) catch return error.InvalidUnicodeSurrogate;
        } else if (std.unicode.utf16IsLowSurrogate(first)) {
            return error.InvalidUnicodeSurrogate;
        }

        return codepoint;
    }

    /// A string, decoded into `buffer` if it is at most `cap` bytes, or read to its end and checked and
    /// called `.long`; a string with no escape is the input's own bytes. Nothing is allocated.
    fn parseStringShort(self: *Parser, comptime cap: usize, buffer: *[cap]u8) Error!typed.ShortText {
        if (self.consume() != '"') return error.UnexpectedToken;
        var run_start = self.index;
        var high = false;
        var short: ShortBuffer(cap) = .{ .buffer = buffer };
        var total: usize = 0;
        var escaped = false;
        while (true) {
            self.scanString(&high);
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            switch (c) {
                '"', '\\' => {
                    const run = try self.validUtf8(self.input[run_start .. self.index - 1], high);
                    total += run.len;
                    if (c == '"' and !escaped) {
                        if (total > self.max_string_len) return error.StringTooLong;
                        return .{ .text = run };
                    }
                    escaped = true;
                    short.put(run);
                    if (c == '"') {
                        if (total > self.max_string_len) return error.StringTooLong;
                        return short.result();
                    }
                    var bytes: [4]u8 = undefined;
                    const count = try self.escapeBytes(&bytes);
                    total += count;
                    if (total > self.max_string_len) return error.StringTooLong;
                    short.put(bytes[0..count]);
                    run_start = self.index;
                    high = false;
                },
                0...31 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    /// The pieces of a string collected into `buffer` while they fit; once one does not, the string is `.long`.
    fn ShortBuffer(comptime cap: usize) type {
        return struct {
            buffer: *[cap]u8,
            length: usize = 0,
            long: bool = false,

            fn put(self: *@This(), bytes: []const u8) void {
                if (!self.long and self.length + bytes.len <= cap) {
                    @memcpy(self.buffer[self.length..][0..bytes.len], bytes);
                    self.length += bytes.len;
                } else self.long = true;
            }

            fn result(self: *const @This()) typed.ShortText {
                return if (self.long) .long else .{ .text = self.buffer[0..self.length] };
            }
        };
    }

    fn parseHex4(self: *Parser) Error!u16 {
        var value: u16 = 0;
        var count: usize = 0;
        while (count < 4) : (count += 1) {
            const c = self.consume() orelse return error.UnexpectedEndOfInput;
            value <<= 4;
            value |= switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => 10 + (c - 'a'),
                'A'...'F' => 10 + (c - 'A'),
                else => return error.InvalidUnicodeEscape,
            };
        }
        return value;
    }

    fn skipString(self: *Parser) Error!void {
        if (self.checked) try self.skipStringChecked() else try self.skipStringTrusted();
    }

    /// Steps over a string literal that is already known to be valid.
    fn skipStringTrusted(self: *Parser) Error!void {
        if (self.consume() != '"') return error.UnexpectedToken;
        while (true) {
            switch (self.consume() orelse return error.UnexpectedEndOfInput) {
                '"' => return,
                '\\' => _ = self.consume() orelse return error.UnexpectedEndOfInput,
                else => {},
            }
        }
    }

    /// Steps over a string literal that must be in canonical form: `skipStringChecked`, and only the escapes that the writer uses
    /// (`\"`, `\\`, `\b \f \n \r \t`, and `\u00xx` in lowercase for the other bytes below 0x20), else `error.NonCanonicalJson`.
    fn skipStringCanonical(self: *Parser) !void {
        const open = self.consume() orelse return error.UnexpectedEndOfInput;
        if (open != '"') return if (isJsonSpace(open)) error.NonCanonicalJson else error.UnexpectedToken;
        const start = self.index;
        var high = false;
        while (true) {
            self.scanString(&high);
            switch (self.consume() orelse return error.UnexpectedEndOfInput) {
                '"' => {
                    if (high and !bulk.validUtf8(self.input[start .. self.index - 1])) return error.InvalidUtf8;
                    return;
                },
                '\\' => switch (self.consume() orelse return error.UnexpectedEndOfInput) {
                    '"', '\\', 'b', 'f', 'n', 'r', 't' => {},
                    '/' => return error.NonCanonicalJson,
                    'u' => {
                        const digits = self.index;
                        const code = try self.unicodeEscape();
                        if (self.index != digits + 4 or code >= 0x20) return error.NonCanonicalJson;
                        switch (code) {
                            0x08, 0x09, 0x0a, 0x0c, 0x0d => return error.NonCanonicalJson,
                            else => {},
                        }
                        for (self.input[digits..self.index]) |digit| if (digit >= 'A' and digit <= 'F') return error.NonCanonicalJson;
                    },
                    else => return error.InvalidStringEscape,
                },
                0...31 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    /// A number that must be in canonical form: the text of its `f64` (`canonicalNumberText`). An integer of at most 15 digits
    /// below 10^15 < 2^53 is its own text, so it needs no conversion, except `-0`.
    fn skipNumberCanonical(self: *Parser) !void {
        const parsed = try self.parseNumberSlice();
        const text = parsed.slice;
        if (!parsed.is_float and text.len <= 15 and !std.mem.eql(u8, text, "-0")) return;
        const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
        if (!std.math.isFinite(value)) return error.InexactNumber;
        var buffer: [float_text_max]u8 = undefined;
        if (!std.mem.eql(u8, text, canonicalNumberText(&buffer, value))) return error.NonCanonicalJson;
    }

    /// The next member of an object being verified as canonical: its key, in `frame.key`, must come after the key before it, and
    /// its colon. Whitespace is not canonical.
    fn canonicalMember(self: *Parser, frame: anytype) !void {
        const start = self.index;
        try self.skipStringCanonical();
        const key = self.input[start..self.index];
        if (!frame.first) switch (utf16KeyOrder(frame.key, key)) {
            .lt => {},
            .eq => return error.DuplicateField,
            .gt => return error.NonCanonicalJson,
        };
        frame.first = false;
        frame.key = key;
        const colon = self.consume() orelse return error.UnexpectedEndOfInput;
        if (colon != ':') return if (isJsonSpace(colon)) error.NonCanonicalJson else error.UnexpectedToken;
    }

    /// Steps over a string literal and checks it: UTF-8, no control character, valid escapes.
    fn skipStringChecked(self: *Parser) Error!void {
        if (self.consume() != '"') return error.UnexpectedToken;
        const start = self.index;
        var high = false;
        while (true) {
            self.scanString(&high);
            switch (self.consume() orelse return error.UnexpectedEndOfInput) {
                '"' => {
                    if (high and !bulk.validUtf8(self.input[start .. self.index - 1])) return error.InvalidUtf8;
                    return;
                },
                '\\' => switch (self.consume() orelse return error.UnexpectedEndOfInput) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                    'u' => _ = try self.unicodeEscape(),
                    else => return error.InvalidStringEscape,
                },
                0...31 => return error.InvalidStringCharacter,
                else => {},
            }
        }
    }

    /// Steps over a value that is already known to be valid, without checking it again, unless
    /// `checked`. Too deep nesting is an error, not a trap.
    fn skipValueTrusted(self: *Parser, depth: usize) Error!void {
        self.skipWhitespace();
        switch (self.peek() orelse return error.UnexpectedEndOfInput) {
            '"' => try self.skipString(),
            '{', '[' => {
                if (depth >= meta.max_nesting) return error.JsonNestingTooDeep;
                const object = self.consume().? == '{';
                const close: u8 = if (object) '}' else ']';
                self.skipWhitespace();
                if (self.peek() == close) {
                    _ = self.consume();
                    return;
                }
                while (true) {
                    if (object) {
                        self.skipWhitespace();
                        try self.skipString();
                        self.skipWhitespace();
                        if (self.consume() != ':') return error.UnexpectedToken;
                    }
                    try self.skipValueTrusted(depth + 1);
                    self.skipWhitespace();
                    const next = self.consume() orelse return error.UnexpectedEndOfInput;
                    if (next == close) return;
                    if (next != ',') return error.UnexpectedToken;
                }
            },
            't' => try self.consumeLiteral("true"),
            'f' => try self.consumeLiteral("false"),
            'n' => try self.consumeLiteral("null"),
            else => _ = try self.parseNumberSlice(),
        }
    }

    fn consumeLiteral(self: *Parser, comptime expected: []const u8) Error!void {
        inline for (expected) |c| {
            if (self.consume() != c) return error.UnexpectedToken;
        }
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.peek()) |c| {
            switch (c) {
                ' ', '\n', '\r', '\t' => _ = self.consume(),
                else => return,
            }
        }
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

test "typed serialize supports rename_all and omit_null_fields" {
    const Example = struct {
        firstName: []const u8,
        internal_id: u32,
        nickname: ?[]const u8,
    };

    const value = Example{
        .firstName = "Ada",
        .internal_id = 42,
        .nickname = null,
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try serializeWith(&out.writer, value, .{
        .rename_all = .snake_case,
        .omit_null_fields = true,
    }, .{});

    try std.testing.expectEqualStrings(
        "{\"first_name\":\"Ada\",\"internal_id\":42}",
        out.written(),
    );
}

test "typed deserialize supports config rename_all" {
    const Example = struct {
        firstName: []const u8,
        accountId: u64,
    };

    const allocator = std.testing.allocator;
    const decoded = try parseSliceWith(Example, allocator, "{\"first_name\":\"Ada\",\"account_id\":99}", .{
        .rename_all = .snake_case,
    }, .{});
    defer allocator.free(decoded.firstName);

    try std.testing.expectEqualStrings("Ada", decoded.firstName);
    try std.testing.expectEqual(@as(u64, 99), decoded.accountId);
}

test "typed deserialize handles escaped strings on direct path" {
    const Example = struct {
        message: []const u8,
        nickname: ?[]const u8,
    };

    const allocator = std.testing.allocator;
    const decoded = try parseSliceWith(Example, allocator, "{\"message\":\"Ada\\nLovelace\",\"nickname\":null}", .{}, .{});
    defer allocator.free(decoded.message);

    try std.testing.expectEqualStrings("Ada\nLovelace", decoded.message);
    try std.testing.expectEqual(@as(?[]const u8, null), decoded.nickname);
}

test "parseSliceAliased reuses unescaped strings from input" {
    const Example = struct {
        message: []const u8,
    };

    const input = "{\"message\":\"Ada\"}";
    const decoded = try parseSliceAliased(Example, std.testing.allocator, input);

    try std.testing.expectEqualStrings("Ada", decoded.message);
    try std.testing.expect(@intFromPtr(decoded.message.ptr) >= @intFromPtr(input.ptr));
    try std.testing.expect(@intFromPtr(decoded.message.ptr) < @intFromPtr(input.ptr) + input.len);
}

test "typed deserialize detects duplicate and unknown fields on direct path" {
    const Example = struct {
        port: u16,
    };

    try std.testing.expectError(
        error.DuplicateField,
        parseSliceWith(Example, std.testing.allocator, "{\"port\":8080,\"port\":9090}", .{}, .{}),
    );

    try std.testing.expectError(
        error.UnknownField,
        parseSliceWith(Example, std.testing.allocator, "{\"port\":8080,\"extra\":1}", .{
            .deny_unknown_fields = true,
        }, .{}),
    );
}

test "reader and writer entrypoints work" {
    const allocator = std.testing.allocator;

    var reader = std.Io.Reader.fixed("{\"service_name\":\"api\",\"port\":8080}");
    const Example = struct {
        serviceName: []const u8,
        port: u16,
    };

    const decoded = try deserializeWith(Example, allocator, &reader, .{
        .rename_all = .snake_case,
    }, .{});
    defer allocator.free(decoded.serviceName);

    try std.testing.expectEqualStrings("api", decoded.serviceName);
    try std.testing.expectEqual(@as(u16, 8080), decoded.port);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try serializeWith(&out.writer, decoded, .{
        .rename_all = .snake_case,
    }, .{});

    try std.testing.expectEqualStrings(
        "{\"service_name\":\"api\",\"port\":8080}",
        out.written(),
    );
}

test "a fixed byte array under the string choice is its raw bytes in a string" {
    const Example = struct { tag: [2]u8 };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serializeWith(&out.writer, Example{ .tag = "ok".* }, .{ .bytes = .string }, .{});
    try std.testing.expectEqualStrings("{\"tag\":\"ok\"}", out.written());

    const decoded = try parseSliceWith(Example, std.testing.allocator, out.written(), .{ .bytes = .string }, .{});
    try std.testing.expectEqualDeep("ok".*, decoded.tag);
}

test "a fixed byte array round-trips as padded standard base64" {
    const Example = struct { digest: [4]u8 };
    const value = Example{ .digest = .{ 0xfb, 0xff, 0x00, 0x3e } };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serializeWith(&out.writer, value, .{ .bytes = .base64 }, .{});
    try std.testing.expectEqualStrings("{\"digest\":\"+/8APg==\"}", out.written());

    const decoded = try parseSliceWith(Example, std.testing.allocator, out.written(), .{ .bytes = .base64 }, .{});
    try std.testing.expectEqualDeep(value, decoded);
}

test "a fixed byte array round-trips as unpadded url-safe base64" {
    const Example = struct { digest: [4]u8 };
    const value = Example{ .digest = .{ 0xfb, 0xff, 0x00, 0x3e } };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serializeWith(&out.writer, value, .{ .bytes = .base64url }, .{});
    try std.testing.expectEqualStrings("{\"digest\":\"-_8APg\"}", out.written());

    const decoded = try parseSliceWith(Example, std.testing.allocator, out.written(), .{ .bytes = .base64url }, .{});
    try std.testing.expectEqualDeep(value, decoded);
}

test "a base64 field that does not decode is refused" {
    const Example = struct { digest: [4]u8 };
    try std.testing.expectError(
        error.InvalidBytes,
        parseSliceWith(Example, std.testing.allocator, "{\"digest\":\"not base64!\"}", .{ .bytes = .base64 }, .{}),
    );
}

test "a type can ask for bytewise field order" {
    const Example = struct {
        zeta: u8,
        alpha: u8,

        pub const serde = .{ .field_order = .bytewise };
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serializeWith(&out.writer, Example{ .zeta = 1, .alpha = 2 }, .{}, .{});
    try std.testing.expectEqualStrings("{\"alpha\":2,\"zeta\":1}", out.written());
}

test "the value writer measures a text for its container bound only when it has one" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const text = "a \"quoted\" text with é and \n an escape";
    // Unbounded (the default): a key, a text and a byte string of the string encoding are written in one pass.
    escape_scans = 0;
    var open = valueWriter(std.testing.allocator, &out.writer, .{ .bytes = .string });
    defer open.deinit();
    try open.beginMap();
    try open.writeText("key");
    try open.writeText(text);
    try open.writeText("bytes");
    try open.writeBytes(text);
    try open.endMap();
    try std.testing.expectEqual(@as(usize, 0), escape_scans);
    const unbounded = try std.testing.allocator.dupe(u8, out.written());
    defer std.testing.allocator.free(unbounded);

    // Bounded: each of the four is measured once, and the output is the same bytes.
    out.clearRetainingCapacity();
    escape_scans = 0;
    var capped = valueWriter(std.testing.allocator, &out.writer, .{ .bytes = .string, .max_container_bytes = 1 << 20 });
    defer capped.deinit();
    try capped.beginMap();
    try capped.writeText("key");
    try capped.writeText(text);
    try capped.writeText("bytes");
    try capped.writeBytes(text);
    try capped.endMap();
    try std.testing.expectEqual(@as(usize, 4), escape_scans);
    try std.testing.expectEqualStrings(unbounded, out.written());
}

test "the integer rule writes an integer only when f64 holds it and its text names it" {
    var buffer: [float_text_max]u8 = undefined;
    // The text written for an integer, or an error; null is the integer's own digits.
    const passes = [_]struct { i128, ?[]const u8 }{
        .{ 0, null },
        .{ 1, null },
        .{ -1, null },
        .{ 1 << 53, null },
        .{ -(1 << 53), null },
        .{ 1 << 54, "18014398509481984" },
        .{ -(1 << 54), "-18014398509481984" },
        .{ 1_000_000_000_000_000_000_000, "1e+21" },
        .{ -1_000_000_000_000_000_000_000, "-1e+21" },
        .{ 10_000_000_000_000_000_000_000, "1e+22" },
    };
    for (passes) |case| {
        const got = try canonicalIntegerText(&buffer, case[0]);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, got.?) else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
    // 2^53 + 1 is not held by f64; 2^60's text names another integer; 10^30 is not held by f64.
    const fails = [_]i128{ (1 << 53) + 1, -(1 << 53) - 1, 1 << 60, -(1 << 60), 1_000_000_000_000_000_000_000_000_000_000, 1_152_921_504_606_847_000 };
    for (fails) |value| try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, value));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, @as(u64, std.math.maxInt(u64))));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, @as(u64, 1152921504606846976)));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, @as(u64, 1152921504606847000)));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, @as(i64, std.math.minInt(i64) + 1)));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, @as(u128, std.math.maxInt(u128))));
    // A comptime integer goes by the same rule, at any size.
    try std.testing.expectEqualStrings("18014398509481984", (try canonicalIntegerText(&buffer, 1 << 54)).?);
    try std.testing.expectEqualStrings("1e+22", (try canonicalIntegerText(&buffer, 10_000_000_000_000_000_000_000)).?);
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, 1 << 60));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, 1 << 200));
    try std.testing.expectError(error.InexactNumber, canonicalIntegerText(&buffer, -(1 << 200)));
}

test "a wide float is written only when f64 holds it and its text reads back as its own type" {
    var buffer: [float_text_max]u8 = undefined;
    inline for (.{ f80, f128 }) |T| {
        // A value that holds f64 0.1 is not the value `0.1` reads as in this type.
        const tenth: T = @as(f64, 0.1);
        try std.testing.expectError(error.InexactNumber, canonicalFloatText(&buffer, tenth));
        // 1/3 in this type is not held by f64.
        const third: T = @as(T, 1) / 3;
        try std.testing.expectError(error.InexactNumber, canonicalFloatText(&buffer, third));
        for ([_]T{ 0.5, 1125899906842624, -2.5, 0 }) |value| {
            const text = try canonicalFloatText(&buffer, value);
            try std.testing.expectEqual(value, try std.fmt.parseFloat(T, text));
        }
        // 2^60 is held by f64, but its text `1152921504606847000` is another value in this type.
        try std.testing.expectError(error.InexactNumber, canonicalFloatText(&buffer, @as(T, 1152921504606846976)));
        try std.testing.expectError(error.NonFiniteFloat, canonicalFloatText(&buffer, std.math.inf(T)));
    }
    try std.testing.expectEqualStrings("1152921504606847000", try canonicalFloatText(&buffer, @as(f64, 1152921504606846976)));
    // A comptime float is read through f64, so f64 holding it is all it needs; the literal 0.1 is not held by f64.
    try std.testing.expectEqualStrings("0.5", try canonicalFloatText(&buffer, 0.5));
    try std.testing.expectError(error.InexactNumber, canonicalFloatText(&buffer, 0.1));
}
