//! The document tree of the formats that parse a whole text before the typed read (TOML and YAML), and the pull
//! deserializer that walks it.
//!
//! The `Storage` of a document owns every table, array and rewritten string, so nothing in the tree is freed by itself: its
//! `deinit` frees them, without recursion, however deep the document is. They are allocated straight from the caller's
//! allocator, not through an arena of their own: a read that keeps its strings gives an arena, and an arena on an arena takes
//! several times the memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic_mod = @import("diagnostic.zig");
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const bulk = @import("bulk.zig");
const float_text = @import("float_text.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const value_mod = @import("value.zig");
const toml = @import("toml.zig");

const Number = typed.Number;
const StringToken = typed.StringToken;
const ValueKind = typed.ValueKind;

/// The most containers a document may hold open at once.
pub const max_nesting = meta.max_nesting;

/// The depth inside one more container, `too_deep` when a reader refuses it. A writer that counts with this has stacks of `max_nesting`.
pub fn deeper(depth: usize, comptime too_deep: anytype) @TypeOf(too_deep)!usize {
    return if (depth == max_nesting) too_deep else depth + 1;
}

/// A string's `allocated` says that its bytes are not in the input: the document's storage keeps them.
pub const Node = union(enum) {
    null,
    bool: bool,
    integer: i128,
    /// A decimal float: its text in the input, which the parser checked. The read converts it, one time, to the type it reads.
    float: []const u8,
    /// A float that a word names: an infinity or a NaN.
    float_word: f64,
    string: StringToken,
    /// A plain YAML `yes`, `no`, `on`, `off`, `y` or `n`: text, which a `bool` field also reads.
    bool_word: struct { text: []const u8, value: bool },
    /// The decoded bytes of a YAML `!!binary` scalar, which no text field takes.
    binary: StringToken,
    array: *Array,
    table: *Table,
    /// A TOML date, time or date-time: its text in the input, which the parser checked. With an `offset` it names an instant,
    /// and without one it is a local time.
    datetime: struct { text: []const u8, offset: bool },

    /// The kind of the node; a date-time is an item of TOML's own and has none.
    pub fn kind(self: Node) error{UnexpectedType}!ValueKind {
        return switch (self) {
            .null => .null,
            .bool => .bool,
            .integer, .float, .float_word => .number,
            .string, .bool_word => .string,
            .binary => .bytes,
            .array => .array,
            .table => .object,
            .datetime => error.UnexpectedType,
        };
    }
};

pub const Array = struct {
    items: std.ArrayList(Node) = .empty,
    /// The array that the storage made before this one.
    older: ?*Array = null,
};

pub const Entry = struct {
    key: StringToken,
    value: Node,
};

/// A table from this many entries on keeps `order`, below it `find` scans. A power of two: the runs are the binary form of
/// the count.
const index_threshold = 16;

/// How TOML made a table, which says what may add to it later. Anything else is a table defined twice (`error.DuplicateField`).
pub const State = enum {
    /// A longer header went through it. A header may name it, which makes it `explicit`. A dotted key may go through it, which makes it `dotted`.
    implicit,
    /// A dotted key went through it. Dotted keys and headers may go through it, and no header may name it.
    dotted,
    /// A header named it, or it is the root. Headers may go through it, and nothing else.
    explicit,
    /// It is an inline table, which is whole where it stands.
    inlined,

    /// The state after a header names the table.
    pub fn named(state: State) error{DuplicateField}!State {
        return switch (state) {
            .implicit => .explicit,
            .dotted, .explicit, .inlined => error.DuplicateField,
        };
    }

    /// The state after a dotted key goes through the table.
    pub fn extended(state: State) error{DuplicateField}!State {
        return switch (state) {
            .implicit, .dotted => .dotted,
            .explicit, .inlined => error.DuplicateField,
        };
    }

    /// The state after a header goes through the table.
    pub fn passed(state: State) error{DuplicateField}!State {
        return switch (state) {
            .implicit, .dotted, .explicit => state,
            .inlined => error.DuplicateField,
        };
    }
};

/// The members of a table or a mapping, in the order of the text.
///
/// The index orders the entries by key with comparisons only: a hash without a secret seed can be attacked with keys that
/// collide. `order` holds the entry indexes as sorted runs whose sizes are the powers of two in the binary form of the count,
/// largest first, so an insert costs O(log² n) amortized and a lookup O(log² n).
pub const Table = struct {
    entries: std.ArrayList(Entry) = .empty,
    order: std.ArrayList(u32) = .empty,
    state: State = .implicit,
    /// The table that the storage made before this one.
    older: ?*Table = null,

    pub fn find(self: *const Table, key: []const u8) ?*Entry {
        const entries = self.entries.items;
        if (entries.len < index_threshold) {
            for (entries) |*entry| {
                if (std.mem.eql(u8, entry.key.bytes, key)) return entry;
            }
            return null;
        }
        const Search = struct {
            entries: []const Entry,
            key: []const u8,

            fn order(search: @This(), index: u32) std.math.Order {
                return std.mem.order(u8, search.key, search.entries[index].key.bytes);
            }
        };
        const search: Search = .{ .entries = entries, .key = key };
        var start: usize = 0;
        var rest = entries.len;
        while (rest != 0) {
            const run_len = @as(usize, 1) << std.math.log2_int(usize, rest);
            const run = self.order.items[start..][0..run_len];
            if (std.sort.binarySearch(u32, run, search, Search.order)) |at| return &entries[run[at]];
            start += run_len;
            rest -= run_len;
        }
        return null;
    }

    fn add(self: *Table, allocator: Allocator, key: StringToken, value: Node) error{ DuplicateField, OutOfMemory }!void {
        if (self.find(key.bytes) != null) return error.DuplicateField;
        try self.entries.append(allocator, .{ .key = key, .value = value });
        const count = self.entries.items.len;
        if (count < index_threshold) return;
        const first: usize = if (count == index_threshold) 0 else count - 1;
        for (first..count) |index| try self.order.append(allocator, @intCast(index));
        // The last run is the new entry and the smaller runs it merges with: its size is the lowest set bit of the count.
        const Less = struct {
            fn less(entries: []const Entry, a: u32, b: u32) bool {
                return std.mem.lessThan(u8, entries[a].key.bytes, entries[b].key.bytes);
            }
        };
        std.sort.pdq(u32, self.order.items[count - (count & (~count +% 1)) ..], @as([]const Entry, self.entries.items), Less.less);
    }
};

/// The memory of one document.
pub const Storage = struct {
    allocator: Allocator,
    /// What is left of the read config's `max_items`, which counts as CBOR and JSON do: every value, and every key of a table.
    items_left: usize = std.math.maxInt(usize),
    /// The read config's `max_depth`, of arrays and tables, and `max_string_len`.
    max_depth: usize = max_nesting,
    max_string_len: usize = std.math.maxInt(usize),
    tables: ?*Table = null,
    arrays: ?*Array = null,
    strings: std.ArrayList([]u8) = .empty,

    pub fn newTable(self: *Storage) Allocator.Error!*Table {
        const table = try self.allocator.create(Table);
        table.* = .{ .older = self.tables };
        self.tables = table;
        return table;
    }

    pub fn newArray(self: *Storage) Allocator.Error!*Array {
        const array = try self.allocator.create(Array);
        array.* = .{ .older = self.arrays };
        self.arrays = array;
        return array;
    }

    /// Adds a member to a table of this document.
    pub fn addEntry(self: *Storage, table: *Table, key: StringToken, value: Node) error{ DuplicateField, TooManyItems, OutOfMemory }!void {
        try self.count(2);
        // Most tables of a long dotted path have one member, so the first takes the room of one.
        if (table.entries.capacity == 0) try table.entries.ensureTotalCapacityPrecise(self.allocator, 1);
        try table.add(self.allocator, key, value);
    }

    /// Adds an item to an array of this document.
    pub fn addItem(self: *Storage, array: *Array, item: Node) error{ TooManyItems, OutOfMemory }!void {
        try self.count(1);
        if (array.items.capacity == 0) try array.items.ensureTotalCapacityPrecise(self.allocator, 1);
        try array.items.append(self.allocator, item);
    }

    /// The first place in the input of a key, a text or a local time, which a read keeps as its text, that is longer than
    /// `max_string_len`; null when none is. These are slices of the input: a decoded string is held to the limit in `keep`.
    /// One pass over the whole tree, so that a read that states no limit pays nothing while it parses.
    fn tooLong(self: *const Storage, root: Node) ?[*]const u8 {
        var first: ?[*]const u8 = self.longText(root);
        var tables = self.tables;
        while (tables) |table| : (tables = table.older) {
            for (table.entries.items) |entry| {
                if (entry.key.bytes.len > self.max_string_len) first = earlier(first, entry.key.bytes.ptr);
                if (self.longText(entry.value)) |at| first = earlier(first, at);
            }
        }
        var arrays = self.arrays;
        while (arrays) |array| : (arrays = array.older) {
            for (array.items.items) |item| {
                if (self.longText(item)) |at| first = earlier(first, at);
            }
        }
        return first;
    }

    /// Where the text of `node` starts, when it is longer than `max_string_len`.
    fn longText(self: *const Storage, node: Node) ?[*]const u8 {
        const text = switch (node) {
            .string, .binary => |token| token.bytes,
            .bool_word => |word| word.text,
            .datetime => |time| if (time.offset) return null else time.text,
            else => return null,
        };
        return if (text.len > self.max_string_len) text.ptr else null;
    }

    fn earlier(first: ?[*]const u8, at: [*]const u8) [*]const u8 {
        const other = first orelse return at;
        return if (@intFromPtr(at) < @intFromPtr(other)) at else other;
    }

    fn count(self: *Storage, items: usize) error{TooManyItems}!void {
        if (self.items_left < items) return error.TooManyItems;
        self.items_left -= items;
    }

    /// Frees the latest string that the storage keeps, which nothing in the tree points to.
    pub fn dropLatest(self: *Storage) void {
        self.allocator.free(self.strings.pop().?);
    }

    /// Takes over the bytes of `builder`, a string that is not in the input.
    /// A decoded string has no place in the input to report, so it is held to `max_string_len` here, where the parser stands.
    pub fn keep(self: *Storage, builder: *std.ArrayList(u8)) (Allocator.Error || error{StringTooLong})![]const u8 {
        if (builder.items.len > self.max_string_len) return error.StringTooLong;
        try self.strings.ensureUnusedCapacity(self.allocator, 1);
        const bytes = try builder.toOwnedSlice(self.allocator);
        self.strings.appendAssumeCapacity(bytes);
        return bytes;
    }

    pub fn deinit(self: *Storage) void {
        while (self.tables) |table| {
            self.tables = table.older;
            table.entries.deinit(self.allocator);
            table.order.deinit(self.allocator);
            self.allocator.destroy(table);
        }
        while (self.arrays) |array| {
            self.arrays = array.older;
            array.items.deinit(self.allocator);
            self.allocator.destroy(array);
        }
        for (self.strings.items) |bytes| self.allocator.free(bytes);
        self.strings.deinit(self.allocator);
    }
};

/// What a format's parser returns.
pub const Parsed = struct {
    root: Node,
    /// The input holds no content, which is also how a struct without fields is written.
    empty: bool = false,
};

/// The deserializer over the tree that `Dialect.parse(&storage, input, &offset)` builds; `offset` is set to the input position of
/// a parse failure. `Dialect.nesting_error` and `Dialect.state_error` are the format's names for those failures.
pub fn Deserializer(comptime Dialect: type) type {
    return struct {
        storage: Storage,
        input: []const u8,
        owns_input: bool,
        /// Set by an aliased read, which keeps the bytes of its strings.
        can_borrow_strings: bool = false,
        root: Node,
        empty_document: bool,
        current: ?*const Node = null,
        stack: [max_nesting]Frame = undefined,
        stack_len: usize = 0,
        empty_table: Table = .{},

        const Self = @This();

        /// The format of the items of its own that this dialect has, if any.
        pub const native_format: ?typed.NativeFormat = Dialect.native_format;

        const Frame = union(enum) {
            array: struct { array: *Array, index: usize },
            object: struct { table: *Table, index: usize },
        };

        pub fn init(
            allocator: Allocator,
            input: []const u8,
            owns_input: bool,
            comptime cfg: anytype,
            diagnostic: ?*diagnostic_mod.Diagnostic,
        ) !Self {
            var storage: Storage = .{
                .allocator = allocator,
                .items_left = meta.limitOf(cfg, "max_items"),
                .max_depth = meta.limitOf(cfg, "max_depth"),
                .max_string_len = meta.limitOf(cfg, "max_string_len"),
            };
            errdefer storage.deinit();
            var offset: ?usize = null;
            errdefer if (diagnostic) |d| {
                d.location.offset = offset;
            };
            if (!bulk.validUtf8(input)) {
                offset = invalidUtf8Offset(input);
                return error.InvalidUtf8;
            }
            try storage.count(1); // the root
            const parsed = try Dialect.parse(&storage, input, &offset);
            if (comptime meta.namesLimit(@TypeOf(cfg), "max_string_len")) if (storage.tooLong(parsed.root)) |at| {
                offset = @intFromPtr(at) - @intFromPtr(input.ptr);
                return error.StringTooLong;
            };
            return .{
                .storage = storage,
                .input = input,
                .owns_input = owns_input,
                .root = parsed.root,
                .empty_document = parsed.empty,
            };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.storage.deinit();
            if (self.owns_input) allocator.free(@constCast(self.input));
        }

        pub fn borrowStrings(self: *Self) bool {
            return self.can_borrow_strings;
        }

        pub fn peekKind(self: *Self) !ValueKind {
            return self.currentNode().kind();
        }

        /// Whether the next value is a date-time, which has no kind.
        pub fn atNative(self: *Self) !bool {
            return self.currentNode().* == .datetime;
        }

        /// A time: an offset date-time, or a text. A local one names no instant.
        pub fn readTimestamp(self: *Self, allocator: Allocator) !Timestamp {
            return switch (self.currentNode().*) {
                .datetime => |time| if (time.offset) try offsetInstant(time.text) else error.UnexpectedType,
                else => typed.readTimestampText(allocator, self),
            };
        }

        /// A `toml.Local`, whose text is the input's own bytes when the read aliases it.
        pub fn readNative(self: *Self, comptime T: type, allocator: Allocator) !T {
            comptime std.debug.assert(T == toml.Local);
            return switch (self.currentNode().*) {
                .datetime => |time| if (time.offset) error.UnexpectedType else .{ .text = if (self.borrowStrings()) time.text else try allocator.dupe(u8, time.text) },
                else => error.UnexpectedType,
            };
        }

        /// A date-time for a dynamic read: one with an offset as a time, a local one as it is.
        pub fn readDynamicNative(self: *Self, allocator: Allocator) !value_mod.Value {
            const time = self.currentNode().datetime;
            if (time.offset) return .{ .timestamp = try offsetInstant(time.text) };
            return .{ .native = .{ .toml = .{ .bytes = try allocator.dupe(u8, time.text), .allocated = true } } };
        }

        /// After `peekKind` said `.number`: whether the node is an integer that fits `T`.
        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {
            return switch (self.currentNode().*) {
                .integer => |value| std.math.cast(T, value) != null,
                else => false,
            };
        }

        pub fn readNull(self: *Self) !void {
            if (self.currentNode().* != .null) return error.UnexpectedType;
        }

        pub fn readBool(self: *Self) !bool {
            return switch (self.currentNode().*) {
                .bool => |value| value,
                .bool_word => |word| word.value,
                else => error.UnexpectedType,
            };
        }

        pub fn readNumber(self: *Self) !Number {
            return switch (self.currentNode().*) {
                .integer => |value| .{ .integer = value },
                .float => |text| .{ .float = try floatOfText(f64, text) },
                .float_word => |value| .{ .float = value },
                else => error.UnexpectedType,
            };
        }

        /// A float field takes an integer or a float, and refuses a number too large for `T` as JSON does.
        pub fn readFloat(self: *Self, comptime T: type) !T {
            return switch (self.currentNode().*) {
                // In one step: by way of a float it would be rounded twice.
                .integer => |value| finiteFloat(T, @floatFromInt(value)),
                .float => |text| floatOfText(T, text),
                .float_word => |value| @floatCast(value),
                else => error.UnexpectedType,
            };
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            return self.handOut(allocator, try self.currentText());
        }

        /// After `peekKind` said `.bytes`: the bytes of a `!!binary` node.
        pub fn readBytes(self: *Self, allocator: Allocator) !StringToken {
            return switch (self.currentNode().*) {
                .binary => |token| self.handOut(allocator, token),
                else => error.UnexpectedType,
            };
        }

        /// The head of a byte field (`typed.ByteItem`): a string, `!!binary` bytes, an array of integers or a null.
        pub fn readByteItem(self: *Self, allocator: Allocator, comptime max: usize) !typed.ByteItem {
            _ = max;
            return switch (self.currentNode().*) {
                .array, .null => switch (try self.beginList()) {
                    .items => |len| .{ .list = len },
                    .none => .none,
                },
                .binary => .{ .bytes = try self.readBytes(allocator) },
                else => .{ .bytes = try self.readString(allocator) },
            };
        }

        /// A name that is only compared, from the document.
        pub fn readStringShort(self: *Self, comptime cap: usize, _: *[cap]u8) !typed.ShortText {
            const token = try self.currentText();
            return if (token.bytes.len > cap) .long else .{ .text = token.bytes };
        }

        fn currentText(self: *Self) !StringToken {
            return switch (self.currentNode().*) {
                .string => |token| token,
                .bool_word => |word| .{ .bytes = word.text, .allocated = false },
                else => error.UnexpectedType,
            };
        }

        /// The document's token for the typed layer. The document goes when the read ends, so a read that keeps the bytes it is
        /// given (an aliased one) gets its own copy of a string with escapes, which is not in the input.
        fn handOut(self: *Self, allocator: Allocator, token: StringToken) !StringToken {
            if (token.allocated and self.borrowStrings()) return .{ .bytes = try allocator.dupe(u8, token.bytes), .allocated = true };
            return .{ .bytes = token.bytes, .allocated = false };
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
            const array = switch (self.currentNode().*) {
                .array => |value| value,
                .null => return .none,
                else => return error.UnexpectedType,
            };
            try self.push(.{ .array = .{ .array = array, .index = 0 } });
            return .{ .items = array.items.items.len };
        }

        pub fn nextArrayItem(self: *Self) !bool {
            const frame = switch (self.currentFrame().*) {
                .array => |*array_frame| array_frame,
                else => return Dialect.state_error,
            };

            if (frame.index >= frame.array.items.items.len) {
                self.pop();
                return false;
            }

            self.current = &frame.array.items.items[frame.index];
            frame.index += 1;
            return true;
        }

        pub fn beginObject(self: *Self) !void {
            if (!try self.beginMap()) return error.UnexpectedType;
        }

        /// The start of a table: false for a null in its place (`typed.ListStart`).
        pub fn beginMap(self: *Self) !bool {
            const table = switch (self.currentNode().*) {
                .table => |value| value,
                // An empty document is the serialized form of a struct without fields.
                .null => if (self.empty_document and self.current == null) &self.empty_table else return false,
                else => return error.UnexpectedType,
            };
            try self.push(.{ .object = .{ .table = table, .index = 0 } });
            return true;
        }

        /// A key that is only compared: it lies in the document, or in the input, until the read ends.
        pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {
            _ = allocator;
            const key = (try self.nextKey()) orelse return null;
            return .{ .bytes = key.bytes, .allocated = false };
        }

        /// The next key of a `SortedMap`, which keeps it.
        pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {
            const key = (try self.nextKey()) orelse return null;
            return try self.handOut(allocator, key);
        }

        fn nextKey(self: *Self) !?StringToken {
            const frame = switch (self.currentFrame().*) {
                .object => |*object_frame| object_frame,
                else => return Dialect.state_error,
            };

            if (frame.index >= frame.table.entries.items.len) {
                self.pop();
                return null;
            }

            const entry = &frame.table.entries.items[frame.index];
            frame.index += 1;
            self.current = &entry.value;
            return entry.key;
        }

        pub fn skipValue(self: *Self, allocator: Allocator) !void {
            _ = self;
            _ = allocator;
        }

        fn currentNode(self: *Self) *const Node {
            return self.current orelse &self.root;
        }

        /// The bytes a list of integers may have as a byte string (`typed.readByteList`).
        pub fn maxStringLen(self: *const Self) usize {
            return self.storage.max_string_len;
        }

        fn push(self: *Self, frame: Frame) !void {
            if (self.stack_len >= self.storage.max_depth) return Dialect.nesting_error;
            self.stack[self.stack_len] = frame;
            self.stack_len += 1;
        }

        fn pop(self: *Self) void {
            self.stack_len -= 1;
        }

        fn currentFrame(self: *Self) *Frame {
            return &self.stack[self.stack_len - 1];
        }
    };
}

/// The instant of the text of an offset date-time that the TOML parser took. By TOML's rules the seconds may be left out, and
/// the digits of a fraction after the ninth are cut off.
fn offsetInstant(text: []const u8) !Timestamp {
    // The date, the separator, the time to the second, a fraction of nine digits and an offset.
    var buffer: [Timestamp.max_read_text]u8 = undefined;
    @memcpy(buffer[0..16], text[0..16]);
    var from: usize = 16;
    var end: usize = 19;
    if (text[from] == ':') {
        buffer[16..19].* = text[16..19].*;
        from = 19;
        if (text[from] == '.') {
            var digits: usize = 0;
            while (std.ascii.isDigit(text[from + 1 + digits])) digits += 1;
            const kept = @min(digits, 9);
            @memcpy(buffer[end..][0 .. 1 + kept], text[from..][0 .. 1 + kept]);
            end += 1 + kept;
            from += 1 + digits;
        }
    } else buffer[16..19].* = ":00".*;
    const zone = text[from..];
    @memcpy(buffer[end..][0..zone.len], zone);
    return Timestamp.parse(buffer[0 .. end + zone.len]);
}

/// The `T` nearest to a decimal float of the document. A number too large for `T` is no infinity (`error.FloatOutOfRange`).
fn floatOfText(comptime T: type, text: []const u8) !T {
    return finiteFloat(T, float_text.parseDecimal(T, text) catch return error.InvalidNumber);
}

/// `value`, a number as a `T`, which is infinite when the number is too large for it.
fn finiteFloat(comptime T: type, value: T) !T {
    if (std.math.isInf(value)) return error.FloatOutOfRange;
    return value;
}

/// Where the first byte that is not UTF-8 is, for the diagnostics of a text that is refused.
fn invalidUtf8Offset(bytes: []const u8) usize {
    var index: usize = 0;
    while (index < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch break;
        if (len > bytes.len - index or !std.unicode.utf8ValidateSlice(bytes[index..][0..len])) break;
        index += len;
    }
    return index;
}
