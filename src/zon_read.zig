//! ZON read-side parser and typed deserializer bridge.
//!
//! This backend leans on Zig's own parser for the syntax tree (`Ast`), checks that the tree is ZON (`validate`), and walks
//! it with the pull-deserializer protocol the typed layer already understands. It does not use `std.zig.ZonGen`, whose cost an
//! input can choose: that interns every name in a hash table without a secret seed, converts every float to an `f128`, and lists
//! every error. Here names are compared, a number is converted when a field reads it, and the first error ends the read. Unlike the
//! binary backends, this path cannot alias final string fields directly back into the caller's input slice, because Zig's parser needs a
//! sentinel-terminated buffer and string literal decoding may allocate.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const ZonGen = std.zig.ZonGen;
const diagnostic_mod = @import("diagnostic.zig");
const typed = @import("typed.zig");
const meta = @import("meta.zig");
const number_text = @import("number_text.zig");
const bulk = @import("bulk.zig");
const float_text = @import("float_text.zig");

const Number = typed.Number;
const ObjectFieldLookup = typed.ObjectFieldLookup;
const StringToken = typed.StringToken;
const ValueKind = typed.ValueKind;

pub const ParseError = anyerror;

pub const ReadConfig = struct {
    limits: meta.Limits = .{},
};

/// The longest slice, which the 32-bit indexes of Zig's parser need a bound on.
const max_slice_bytes = 128 * 1024 * 1024;

fn checkSliceLen(len: usize) error{InputTooLarge}!void {
    if (len > max_slice_bytes) return error.InputTooLarge;
}

test "a slice has a fixed bound, at the length the parser's indexes allow" {
    try checkSliceLen(max_slice_bytes);
    try std.testing.expectError(error.InputTooLarge, checkSliceLen(max_slice_bytes + 1));
}

/// The most containers open at once, and the most tokens foreign to ZON a document may hold (`checkTokens`).
const max_nesting = meta.max_nesting;

/// The longest number literal in bytes. The largest `f128` has 4,933 digits. A read scans a literal more than once, and the decimal
/// digits of one that a wide float field reads cost the square of their count.
const max_number_len = 16 * 1024;

/// A struct of up to this many fields compares its names in pairs, a larger one sorts them.
const pairwise_names = 16;

/// An open container and how many of its items have been read.
const Frame = struct { node: Ast.Node.Index, index: usize = 0, array: bool };

/// What a node of a validated tree is. A number is its literal, without the sign.
const Item = union(enum) {
    null,
    bool: bool,
    int: Integer,
    float: Float,
    char: u21,
    inf: bool,
    nan,
    string,
    name,
    array,
    /// `.{}`, which is also an empty array.
    empty,
    object,
};

/// `text` is the literal without the sign.
const Integer = struct {
    negative: bool,
    text: []const u8,
    /// The base stands for a magnitude beyond a `u64`.
    magnitude: union(enum) { small: u64, big: std.zig.number_literal.Base },
};

const Float = struct { negative: bool, text: []const u8 };

/// A name written with an escape: its token, and where its text is in `names`.
const DecodedName = struct { token: Ast.TokenIndex, start: u32, len: u32 };

const FieldName = struct {
    text: []const u8,
    token: Ast.TokenIndex,

    fn less(_: void, a: FieldName, b: FieldName) bool {
        return std.mem.lessThan(u8, a.text, b.text);
    }
};

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !ZonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const raw_input = try reader.allocRemaining(allocator, .limited(meta.limitOf(cfg, "max_input_bytes")));
    defer allocator.free(raw_input);

    const input = try allocator.dupeSentinel(u8, raw_input, 0);
    return ZonDeserializer(@TypeOf(cfg)).init(allocator, input, cfg);
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !ZonDeserializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    try checkSliceLen(input.len);
    return ZonDeserializer(@TypeOf(cfg)).init(allocator, try allocator.dupeSentinel(u8, input, 0), cfg);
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

pub fn ZonDeserializer(comptime Config: type) type {
    return struct {
        allocator: Allocator,
        input: [:0]const u8,
        cfg: Config,
        ast: ?Ast = null,
        /// Whether the tree in `ast` is ZON. When it is not, `last_error_location` says where.
        valid: bool = false,
        /// The node being read, the root when null.
        current: ?Ast.Node.Index = null,
        /// The text of the names written with an escape, and where each is, in the order of their tokens.
        names: std.ArrayList(u8) = .empty,
        decoded: std.ArrayList(DecodedName) = .empty,
        stack: [max_nesting]Frame = undefined,
        stack_len: usize = 0,
        last_error_location: ?diagnostic_mod.Location = null,
        max_depth: meta.Held(Config, "max_depth"),
        max_string_len: meta.Held(Config, "max_string_len"),
        /// What is left of `max_items`.
        items_left: meta.Held(Config, "max_items"),

        const Self = @This();
        pub const identifier_names = true;

        /// `.{}` is an empty list and an empty struct, and `peekKind` calls it an object (`peekEmptyContainer`).
        pub const form = @import("zon.zig").form;

        fn init(allocator: Allocator, input: [:0]const u8, cfg: Config) Self {
            return .{
                .allocator = allocator,
                .input = input,
                .cfg = cfg,
                .max_depth = .of(cfg),
                .max_string_len = .of(cfg),
                .items_left = .of(cfg),
            };
        }

        pub fn maxStringLen(self: *const Self) usize {
            return self.max_string_len.get();
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            _ = allocator;
            self.names.deinit(self.allocator);
            self.decoded.deinit(self.allocator);
            if (self.ast) |*ast| ast.deinit(self.allocator);
            self.allocator.free(self.input);
        }

        pub fn finish(self: *Self) !void {
            try self.ensureParsed();
        }

        pub fn borrowStrings(self: *Self) bool {
            _ = self;
            return false;
        }

        pub fn errorLocation(self: *Self) diagnostic_mod.Location {
            if (self.last_error_location) |location| return location;

            if (self.ast) |ast| {
                return locationFromAstToken(ast, ast.nodeMainToken(self.currentNode()), 0);
            }

            return .{};
        }

        pub fn peekKind(self: *Self) !ValueKind {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .null => .null,
                .bool => .bool,
                .int, .float, .char, .inf, .nan => .number,
                .string, .name => .string,
                .array => .array,
                .object, .empty => .object,
            };
        }

        /// Whether the next value is `.{}`, which is not taken.
        pub fn peekEmptyContainer(self: *Self) !bool {
            try self.ensureParsed();
            return self.currentItem() == .empty;
        }

        /// After `peekKind` said `.number`: whether the literal is an integer that fits `T`. A float literal is not one, whatever
        /// its value: an untagged union goes by the literal.
        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .int => |literal| if (integerOf(T, literal)) |_| true else |_| false,
                .char => |value| std.math.cast(T, value) != null,
                else => false,
            };
        }

        pub fn readNull(self: *Self) !void {
            try self.ensureParsed();
            if (self.currentItem() != .null) return self.failCurrent(error.UnexpectedType);
        }

        pub fn readBool(self: *Self) !bool {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .bool => |value| value,
                else => self.failCurrent(error.UnexpectedType),
            };
        }

        pub fn readNumber(self: *Self) !Number {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .int, .char => .{ .integer = try self.readInt(i128) },
                .float, .inf, .nan => .{ .float = try self.readFloat(f64) },
                else => self.failCurrent(error.UnexpectedType),
            };
        }

        pub fn readInt(self: *Self, comptime T: type) !T {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .int => |literal| integerOf(T, literal) catch |err| self.failCurrent(err),
                // A whole float literal is an integer, decided on the text of the literal (see `integerFromFloatLiteral`).
                .float => |literal| integerFromFloatLiteral(T, literal) catch |err| self.failCurrent(err),
                .char => |value| std.math.cast(T, value) orelse self.failCurrent(error.IntegerOverflow),
                else => self.failCurrent(error.UnexpectedType),
            };
        }

        /// A number in the type of the field, rounded once. An infinity is the word `inf`, so a literal that gives one is too large.
        pub fn readFloat(self: *Self, comptime T: type) !T {
            try self.ensureParsed();
            const value: T = switch (self.currentItem()) {
                .int => |literal| try self.floatOfInteger(T, literal),
                .float => |literal| blk: {
                    const magnitude = float_text.parse(T, literal.text) catch return self.failCurrent(error.InvalidNumber);
                    break :blk if (literal.negative) -magnitude else magnitude;
                },
                .inf => |negative| return if (negative) -std.math.inf(T) else std.math.inf(T),
                .nan => return std.math.nan(T),
                .char => |value| @floatFromInt(value),
                else => return self.failCurrent(error.UnexpectedType),
            };
            if (std.math.isInf(value)) return self.failCurrent(error.FloatOutOfRange);
            return value;
        }

        fn floatOfInteger(self: *Self, comptime T: type, literal: Integer) !T {
            const magnitude: T = switch (literal.magnitude) {
                // An `f128` holds every `u64`, so this rounds once.
                .small => |value| @floatCast(@as(f128, @floatFromInt(value))),
                .big => float_text.parse(T, literal.text) catch return self.failCurrent(error.InvalidNumber),
            };
            return if (literal.negative) -magnitude else magnitude;
        }

        pub fn readEnumTag(self: *Self, comptime T: type) !T {
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .name => std.meta.stringToEnum(T, self.currentName()) orelse return self.failCurrent(error.InvalidEnumTag),
                .int, .float, .char => std.enums.fromInt(T, try self.readInt(@typeInfo(T).@"enum".tag_type)) orelse
                    return self.failCurrent(error.InvalidEnumTag),
                .string => blk: {
                    const cap = comptime typed.longestEnumName(@typeInfo(T).@"enum");
                    var buffer: [cap]u8 = undefined;
                    break :blk switch (try self.readStringShort(cap, &buffer)) {
                        .text => |bytes| std.meta.stringToEnum(T, bytes) orelse return self.failCurrent(error.InvalidEnumTag),
                        .long => return self.failCurrent(error.InvalidEnumTag),
                    };
                },
                else => return self.failCurrent(error.UnexpectedType),
            };
        }

        pub fn readString(self: *Self, allocator: Allocator) !StringToken {
            _ = allocator;
            try self.ensureParsed();
            const token = try self.readLiteralBytes();
            errdefer token.deinit(self.allocator);
            // The input is UTF-8 (`ensureParsed`), but an escape can make a byte that is not.
            if (!bulk.validUtf8(token.bytes)) return self.failCurrent(error.InvalidUtf8);
            return token;
        }

        /// The head of a byte field (`typed.ByteItem`): a string literal, whose bytes the field takes as they are (`"\xff"` is
        /// one byte), a tuple of integers or `null`.
        pub inline fn readByteItem(self: *Self, memory: anytype, comptime max: usize) !typed.ByteItem {
            _ = max;
            try self.ensureParsed();
            return switch (self.currentItem()) {
                .string => .{ .bytes = try self.buildBytes(memory, self.currentNode()) },
                .name => .{ .bytes = .{ .bytes = self.currentName(), .allocated = false } },
                .array, .empty, .null => switch (try self.beginList()) {
                    .items => |len| .{ .list = len },
                    .none => .none,
                },
                else => self.failCurrent(error.UnexpectedType),
            };
        }

        /// The bytes of a string literal, measured first and then written into their exact number from `memory`, an `Allocator` or
        /// a `typed.FixedPlace`.
        fn buildBytes(self: *Self, memory: anytype, ast_node: Ast.Node.Index) !StringToken {
            const ast = self.ast.?;
            var measure: std.Io.Writer.Discarding = .init(&.{});
            try self.checkLiteral(ast, ast_node, ZonGen.parseStrLit(&ast, ast_node, &measure.writer) catch unreachable);
            const bytes = try memory.alloc(u8, @intCast(measure.fullCount()));
            var out: std.Io.Writer = .fixed(bytes);
            _ = ZonGen.parseStrLit(&ast, ast_node, &out) catch unreachable;
            return .{ .bytes = bytes, .allocated = true };
        }

        /// The bytes of a string literal or of a name, on a parsed document.
        fn readLiteralBytes(self: *Self) !StringToken {
            return switch (self.currentItem()) {
                .string => try self.parseStringToken(self.currentNode()),
                .name => .{ .bytes = self.currentName(), .allocated = false },
                else => return self.failCurrent(error.UnexpectedType),
            };
        }

        /// A string compared with names a type declares, decoded into `buffer` without allocating (see
        /// `typed.ShortText`). A literal whose decoded text is longer than `cap` is `.long`, and is still checked to
        /// its end, so an invalid escape is refused as it is when the text is allocated. A text that is not UTF-8 is no
        /// declared name, so it is not checked for that.
        pub fn readStringShort(self: *Self, comptime cap: usize, buffer: *[cap]u8) !typed.ShortText {
            try self.ensureParsed();
            const ast_node = switch (self.currentItem()) {
                .string => self.currentNode(),
                .name => return .{ .text = self.currentName() },
                else => return self.failCurrent(error.UnexpectedType),
            };
            const ast = self.ast.?;
            var fixed: std.Io.Writer = .fixed(buffer);
            const parsed = ZonGen.parseStrLit(&ast, ast_node, &fixed);
            if (parsed) |result| {
                try self.checkLiteral(ast, ast_node, result);
                return .{ .text = fixed.buffered() };
            } else |_| {
                // Too long for every name: read to its end, still, to check it.
                var discard: std.Io.Writer.Discarding = .init(&.{});
                try self.checkLiteral(ast, ast_node, ZonGen.parseStrLit(&ast, ast_node, &discard.writer) catch unreachable);
                return .long;
            }
        }

        fn checkLiteral(self: *Self, ast: std.zig.Ast, ast_node: std.zig.Ast.Node.Index, result: std.zig.string_literal.Result) !void {
            switch (result) {
                .success => {},
                .failure => |err| {
                    const token = ast.nodeMainToken(ast_node);
                    self.last_error_location = locationFromAstToken(ast, token, @intCast(err.offset()));
                    return error.InvalidStringLiteral;
                },
            }
        }

        pub fn beginArray(self: *Self) !void {
            _ = try self.beginArrayLen();
        }

        pub fn beginArrayLen(self: *Self) !?usize {
            return switch (try self.beginList()) {
                .items => |len| len,
                .none => self.failCurrent(error.UnexpectedType),
            };
        }

        /// The start of a tuple, or a `null` in its place (`typed.ListStart`).
        pub fn beginList(self: *Self) !typed.ListStart {
            try self.ensureParsed();
            const node = self.currentNode();
            switch (self.currentItem()) {
                .array, .empty => try self.push(.{ .node = node, .array = true }),
                .null => return .none,
                else => return self.failCurrent(error.UnexpectedType),
            }
            var buffer: [2]Ast.Node.Index = undefined;
            return .{ .items = children(&self.ast.?, &buffer, node).len };
        }

        pub fn nextArrayItem(self: *Self) !bool {
            return self.nextChild(true);
        }

        pub fn beginObject(self: *Self) !void {
            if (!try self.beginMap()) return self.failCurrent(error.UnexpectedType);
        }

        /// The start of a struct literal: false for a `null` in its place (`typed.ListStart`).
        pub fn beginMap(self: *Self) !bool {
            try self.ensureParsed();
            switch (self.currentItem()) {
                .object, .empty => try self.push(.{ .node = self.currentNode(), .array = false }),
                .null => return false,
                else => return self.failCurrent(error.UnexpectedType),
            }
            return true;
        }

        /// Moves to the next item of the innermost container, or closes it when it has none.
        fn nextChild(self: *Self, array: bool) !bool {
            const frame = self.currentFrame();
            if (frame.array != array) return error.InvalidZonState;
            var buffer: [2]Ast.Node.Index = undefined;
            const items = children(&self.ast.?, &buffer, frame.node);
            if (frame.index >= items.len) {
                self.stack_len -= 1;
                return false;
            }
            self.current = items[frame.index];
            frame.index += 1;
            return true;
        }

        pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {
            _ = allocator;
            const name = (try self.nextName()) orelse return null;
            if (!bulk.validUtf8(name)) return self.failCurrent(error.InvalidUtf8);
            return .{ .bytes = name, .allocated = false };
        }

        /// The next field name of the object being read, decoded; null closes the object.
        fn nextName(self: *Self) !?[]const u8 {
            if (!try self.nextChild(false)) return null;
            return self.nameText(fieldToken(&self.ast.?, self.currentNode()));
        }

        pub fn nextObjectFieldIndex(self: *Self, comptime T: type, comptime cfg: anytype) !ObjectFieldLookup {
            const name = (try self.nextName()) orelse return .end;
            if (typed.matchStructFieldIndex(T, cfg, name)) |index| return .{ .field_index = index };
            if (!bulk.validUtf8(name)) return self.failCurrent(error.InvalidUtf8);
            return .unknown;
        }

        pub fn skipValue(self: *Self, allocator: Allocator) !void {
            _ = self;
            _ = allocator;
        }

        fn ensureParsed(self: *Self) !void {
            if (self.valid) return;
            if (self.ast != null) return error.ParseZon;

            if (!bulk.validUtf8(self.input)) return error.InvalidUtf8;
            try self.checkTokens();
            self.ast = try Ast.parse(self.allocator, self.input, .{ .mode = .zon, .recover = false });
            const ast = &self.ast.?;
            if (ast.errors.len != 0) return self.refuse(ast.errors[0].token, ast.errorOffset(ast.errors[0]));

            try self.decodeNames();
            var field_names: std.ArrayList(FieldName) = .empty;
            defer field_names.deinit(self.allocator);
            try self.validate(ast.rootDecls()[0], &field_names);
            self.valid = true;
        }

        /// The document is not ZON at `offset` bytes into `token`.
        fn refuse(self: *Self, token: Ast.TokenIndex, offset: usize) error{ParseZon} {
            self.last_error_location = locationFromAstToken(self.ast.?, token, offset);
            return error.ParseZon;
        }

        /// Checks every `@"..."` name and keeps the text of those with an escape.
        fn decodeNames(self: *Self) !void {
            const ast = &self.ast.?;
            for (ast.tokens.items(.tag), ast.tokens.items(.start), 0..) |tag, start, index| {
                if (tag != .identifier or self.input[start] != '@') continue;
                const token: Ast.TokenIndex = @intCast(index);
                const quoted = ast.tokenSlice(token)[1..];
                const at = self.names.items.len;
                var writer: std.Io.Writer.Allocating = .fromArrayList(self.allocator, &self.names);
                const result = std.zig.string_literal.parseWrite(&writer.writer, quoted);
                self.names = writer.toArrayList();
                switch (result catch return error.OutOfMemory) {
                    .success => {},
                    .failure => |err| return self.refuse(token, 1 + err.offset()),
                }
                const text = self.names.items[at..];
                if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return self.refuse(token, 0);
                if (std.mem.findScalar(u8, quoted, '\\') == null) {
                    self.names.shrinkRetainingCapacity(at);
                } else {
                    try self.decoded.append(self.allocator, .{ .token = token, .start = @intCast(at), .len = @intCast(text.len) });
                }
            }
        }

        /// The text of the name `token`, which `decodeNames` has checked.
        fn nameText(self: *const Self, token: Ast.TokenIndex) []const u8 {
            const slice = self.ast.?.tokenSlice(token);
            if (slice[0] != '@') return slice;
            const Search = struct {
                fn order(wanted: Ast.TokenIndex, name: DecodedName) std.math.Order {
                    return std.math.order(wanted, name.token);
                }
            };
            const found = std.sort.binarySearch(DecodedName, self.decoded.items, token, Search.order) orelse return slice[2 .. slice.len - 1];
            const name = self.decoded.items[found];
            return self.names.items[name.start..][0..name.len];
        }

        /// Refuses the node and what it holds unless it is ZON: Zig's parser takes any expression where a value is due. A string
        /// literal is checked when it is read. The depth is within `max_nesting` (`checkTokens`). `field_names` is scratch.
        /// What the read config's limits refuse is refused here too, for every node, read or skipped.
        fn validate(self: *Self, node: Ast.Node.Index, field_names: *std.ArrayList(FieldName)) error{ ParseZon, OutOfMemory, TooManyItems, StringTooLong, InvalidStringLiteral }!void {
            const ast = &self.ast.?;
            const token = ast.nodeMainToken(node);
            try self.takeItems(1, token);
            switch (ast.nodeTag(node)) {
                .string_literal, .multiline_string_literal => if (comptime @TypeOf(self.max_string_len).named) {
                    var discard: std.Io.Writer.Discarding = .init(&.{});
                    try self.checkLiteral(ast.*, node, ZonGen.parseStrLit(ast, node, &discard.writer) catch unreachable);
                    try self.checkStringLen(@intCast(discard.fullCount()), token);
                },
                .enum_literal => if (comptime @TypeOf(self.max_string_len).named) try self.checkStringLen(self.nameText(token).len, token),
                .number_literal => try self.checkNumber(token, false),
                .char_literal => switch (std.zig.parseCharLiteral(ast.tokenSlice(token))) {
                    .success => {},
                    .failure => |err| return self.refuse(token, err.offset()),
                },
                .identifier => if (word(ast.tokenSlice(token)) == null) return self.refuse(token, 0),
                .negation => {
                    const operand = ast.nodeData(node).node;
                    const operand_token = ast.nodeMainToken(operand);
                    switch (ast.nodeTag(operand)) {
                        .number_literal => try self.checkNumber(operand_token, true),
                        .identifier => if (!std.mem.eql(u8, ast.tokenSlice(operand_token), "inf")) return self.refuse(token, 0),
                        else => return self.refuse(token, 0),
                    }
                },
                .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma => {
                    var buffer: [2]Ast.Node.Index = undefined;
                    for (children(ast, &buffer, node)) |item| try self.validate(item, field_names);
                },
                .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const fields = children(ast, &buffer, node);
                    try self.takeItems(fields.len, token);
                    if (comptime @TypeOf(self.max_string_len).named) for (fields) |field| {
                        const name = fieldToken(ast, field);
                        try self.checkStringLen(self.nameText(name).len, name);
                    };
                    try self.checkRepeats(fields, field_names);
                    for (fields) |field| try self.validate(field, field_names);
                },
                .array_init_one, .array_init_one_comma, .array_init, .array_init_comma, .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                    // The type before the brace is what is not ZON.
                    var buffer: [2]Ast.Node.Index = undefined;
                    const type_node = if (ast.fullStructInit(&buffer, node)) |full| full.ast.type_expr else ast.fullArrayInit(&buffer, node).?.ast.type_expr;
                    return self.refuse(ast.nodeMainToken(type_node.unwrap().?), 0);
                },
                else => return self.refuse(token, 0),
            }
        }

        fn takeItems(self: *Self, count: usize, token: Ast.TokenIndex) error{TooManyItems}!void {
            self.items_left.take(count) catch |err| {
                self.last_error_location = locationFromAstToken(self.ast.?, token, 0);
                return err;
            };
        }

        fn checkStringLen(self: *Self, len: usize, token: Ast.TokenIndex) error{StringTooLong}!void {
            if (len > self.max_string_len.get()) {
                self.last_error_location = locationFromAstToken(self.ast.?, token, 0);
                return error.StringTooLong;
            }
        }

        fn checkNumber(self: *Self, token: Ast.TokenIndex, negative: bool) error{ParseZon}!void {
            switch (std.zig.parseNumberLiteral(self.ast.?.tokenSlice(token))) {
                // `-0` could be meant as the integer or as the float `-0.0`.
                .int => |value| if (negative and value == 0) return self.refuse(token, 0),
                .big_int, .float => {},
                .failure => |err| return self.refuse(token, switch (err) {
                    inline else => |detail| switch (@TypeOf(detail)) {
                        void => 0,
                        usize => detail,
                        else => detail.i,
                    },
                }),
            }
        }

        /// Refuses a struct that names a field twice. The names are compared, with no hash: names that collide in one are easy to
        /// write.
        fn checkRepeats(self: *Self, fields: []const Ast.Node.Index, names: *std.ArrayList(FieldName)) error{ ParseZon, OutOfMemory }!void {
            const ast = &self.ast.?;
            names.clearRetainingCapacity();
            try names.ensureTotalCapacity(self.allocator, fields.len);
            for (fields) |field| {
                const token = fieldToken(ast, field);
                const name: FieldName = .{ .text = self.nameText(token), .token = token };
                if (fields.len <= pairwise_names) {
                    for (names.items) |earlier| if (std.mem.eql(u8, earlier.text, name.text)) return self.refuse(earlier.token, 0);
                }
                names.appendAssumeCapacity(name);
            }
            if (fields.len <= pairwise_names) return;
            std.sort.pdq(FieldName, names.items, {}, FieldName.less);
            for (names.items[1..], names.items[0 .. names.items.len - 1]) |a, b| {
                if (std.mem.eql(u8, a.text, b.text)) return self.refuse(@min(a.token, b.token), 0);
            }
        }

        /// Bounds the recursion of Zig's parser, which has no limit of its own and parses any Zig expression where a value is due,
        /// so that `.{` or `!` repeated overflows the stack. Each of its steps down takes a brace or a token that ZON has no use
        /// for, so its depth is at most the braces open and those tokens together. A document of up to `max_depth` bytes cannot be deep.
        fn checkTokens(self: *Self) !void {
            const max_depth = self.max_depth.get();
            if (self.input.len <= max_depth) return;
            var tokenizer: std.zig.Tokenizer = .init(self.input);
            var braces: usize = 0;
            var foreign: usize = 0;
            var previous: std.zig.Token.Tag = .eof;
            while (true) {
                const token = tokenizer.next();
                switch (token.tag) {
                    .eof => return,
                    .l_brace => braces += 1,
                    .r_brace => braces -|= 1,
                    .period,
                    .comma,
                    .equal,
                    .identifier,
                    .string_literal,
                    .multiline_string_literal_line,
                    .char_literal,
                    .doc_comment,
                    .container_doc_comment,
                    => {},
                    .number_literal => if (token.loc.end - token.loc.start > max_number_len) {
                        self.last_error_location = diagnostic_mod.locationFromOffset(self.input, token.loc.start);
                        return error.InvalidNumber;
                    },
                    // One sign is a number's; a second is an operator on the first.
                    .minus => if (previous == .minus) {
                        foreign += 1;
                    },
                    else => foreign += 1,
                }
                if (braces > max_depth or foreign > max_nesting) {
                    self.last_error_location = diagnostic_mod.locationFromOffset(self.input, token.loc.start);
                    return if (braces > max_depth) error.ZonNestingTooDeep else error.ParseZon;
                }
                previous = token.tag;
            }
        }

        /// The bytes of a string literal, in one pass into a buffer that is cut to size. `buildBytes` gives the same bytes in two
        /// passes, which make the parse of a document of texts 3% to 4% longer (`zig build bench-zon`).
        fn parseStringToken(self: *Self, ast_node: Ast.Node.Index) !StringToken {
            const ast = self.ast.?;
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer out.deinit();

            try out.ensureUnusedCapacity(ZonGen.strLitSizeHint(&ast, ast_node));
            const result = ZonGen.parseStrLit(&ast, ast_node, &out.writer) catch return error.OutOfMemory;
            try self.checkLiteral(ast, ast_node, result);

            return .{
                .bytes = try out.toOwnedSlice(),
                .allocated = true,
            };
        }

        fn currentNode(self: *Self) Ast.Node.Index {
            return self.current orelse self.ast.?.rootDecls()[0];
        }

        fn currentItem(self: *Self) Item {
            return itemOf(&self.ast.?, self.currentNode());
        }

        /// The text of the enum literal being read.
        fn currentName(self: *Self) []const u8 {
            return self.nameText(self.ast.?.nodeMainToken(self.currentNode()));
        }

        fn currentFrame(self: *Self) *Frame {
            return &self.stack[self.stack_len - 1];
        }

        fn push(self: *Self, frame: Frame) !void {
            if (self.stack_len == self.stack.len) return error.ZonNestingTooDeep;
            self.stack[self.stack_len] = frame;
            self.stack_len += 1;
        }

        fn failCurrent(self: *Self, err: anyerror) anyerror {
            self.last_error_location = self.errorLocation();
            return err;
        }
    };
}

/// The items of an array or the values of a struct's fields, in `buffer` when there are at most two.
fn children(ast: *const Ast, buffer: *[2]Ast.Node.Index, node: Ast.Node.Index) []const Ast.Node.Index {
    if (ast.fullStructInit(buffer, node)) |full| return full.ast.fields;
    return ast.fullArrayInit(buffer, node).?.ast.elements;
}

/// The name token of the struct field whose value is `value`: `.name = value`.
fn fieldToken(ast: *const Ast, value: Ast.Node.Index) Ast.TokenIndex {
    return ast.firstToken(value) - 2;
}

/// The five words of ZON that are values.
fn word(text: []const u8) ?Item {
    const words = std.StaticStringMap(Item).initComptime(.{
        .{ "null", .null },
        .{ "true", Item{ .bool = true } },
        .{ "false", Item{ .bool = false } },
        .{ "inf", Item{ .inf = false } },
        .{ "nan", .nan },
    });
    return words.get(text);
}

/// What `node` is, in a tree that `validate` accepted.
fn itemOf(ast: *const Ast, node: Ast.Node.Index) Item {
    // Zig's tokenizer finds the end of a token again, so its text is asked for only where the kind needs it.
    const token = ast.nodeMainToken(node);
    return switch (ast.nodeTag(node)) {
        .string_literal, .multiline_string_literal => .string,
        .enum_literal => .name,
        .number_literal => numberOf(false, ast.tokenSlice(token)),
        .char_literal => .{ .char = std.zig.parseCharLiteral(ast.tokenSlice(token)).success },
        .identifier => word(ast.tokenSlice(token)).?,
        .negation => blk: {
            const operand = ast.nodeData(node).node;
            if (ast.nodeTag(operand) == .identifier) break :blk .{ .inf = true };
            break :blk numberOf(true, ast.tokenSlice(ast.nodeMainToken(operand)));
        },
        .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => blk: {
            var buffer: [2]Ast.Node.Index = undefined;
            break :blk if (children(ast, &buffer, node).len == 0) .empty else .object;
        },
        else => .array,
    };
}

fn numberOf(negative: bool, text: []const u8) Item {
    return switch (std.zig.parseNumberLiteral(text)) {
        .int => |value| .{ .int = .{ .negative = negative, .text = text, .magnitude = .{ .small = value } } },
        .big_int => |base| .{ .int = .{ .negative = negative, .text = text, .magnitude = .{ .big = base } } },
        .float => .{ .float = .{ .negative = negative, .text = text } },
        .failure => unreachable, // `checkNumber` refused it
    };
}

fn integerOf(comptime T: type, literal: Integer) !T {
    switch (literal.magnitude) {
        .small => |magnitude| {
            const value: i65 = magnitude;
            return std.math.cast(T, if (literal.negative) -value else value) orelse error.IntegerOverflow;
        },
        .big => |base| {
            if (base == .decimal) return number_text.integerFromDecimal(T, literal.negative, literal.text);
            // One bit more than `T`: the magnitude of the smallest signed value fits.
            const Magnitude = @Int(.unsigned, @typeInfo(T).int.bits + 1);
            const magnitude = std.fmt.parseInt(Magnitude, literal.text[2..], @backingInt(base)) catch |err| return switch (err) {
                error.Overflow => error.IntegerOverflow,
                error.InvalidCharacter => error.InvalidNumber,
            };
            const value: @Int(.signed, @typeInfo(T).int.bits + 2) = magnitude;
            return std.math.cast(T, if (literal.negative) -value else value) orelse error.IntegerOverflow;
        },
    }
}

/// The integer that a float literal has as its exact value, from its text. A decimal literal goes to
/// `number_text.integerFromDecimal`, a hex float to `integerFromHexFloat`, so no value is rounded, and a literal with
/// a fraction left is `error.UnexpectedType`, one out of range `error.IntegerOverflow`.
fn integerFromFloatLiteral(comptime T: type, literal: Float) !T {
    const text = literal.text;
    if (text.len > 1 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
        return number_text.integerFromHexFloat(T, literal.negative, text);
    }
    return number_text.integerFromDecimal(T, literal.negative, text);
}

fn locationFromAstToken(ast: Ast, token: Ast.TokenIndex, extra_column_offset: usize) diagnostic_mod.Location {
    const raw = ast.tokenLocation(0, token);
    return .{
        .offset = ast.tokenStart(token) + extra_column_offset,
        .line = raw.line + 1,
        .column = raw.column + extra_column_offset + 1,
    };
}
