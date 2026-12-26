//! YAML read-side parser and typed deserializer bridge.
//!
//! This parser takes a subset of YAML 1.2 and refuses everything outside it, so that no input is read with data dropped or
//! changed. The subset is one document of block and flow collections, scalars in all five styles, scalar keys behind `? `, and
//! `!!binary` before a scalar. Anchors, aliases, other tags, directives, a second document, a collection as a key and a pair
//! inside a flow sequence are errors.
//!
//! The parser takes the input line by line, with one line of lookahead (`Parser.current`): what is a comment or indentation
//! depends on whether a line is part of a scalar, which only the node that reads it knows.

const std = @import("std");
const diagnostic_mod = @import("diagnostic.zig");
const Allocator = std.mem.Allocator;
const meta = @import("meta.zig");
const typed = @import("typed.zig");
const document = @import("document.zig");
const float_text = @import("float_text.zig");

const StringToken = typed.StringToken;
const Node = document.Node;
const Array = document.Array;
const Table = document.Table;

pub const ParseError = anyerror;

pub const ReadConfig = struct {
    max_input_bytes: usize = 16 * 1024 * 1024,
    /// The most data items in the whole input, mappings and sequences included; keys and values each counted. The read builds a tree of them.
    max_items: usize = std.math.maxInt(usize),
};

const Line = struct {
    indent: usize,
    /// The line without its indentation and trailing white space.
    content: []const u8,
    /// False where what is at hand is the rest of a line behind an indicator that no block collection may follow.
    opens_block: bool = true,
};

pub const YamlDeserializer = document.Deserializer(struct {
    pub const nesting_error = error.YamlNestingTooDeep;
    pub const state_error = error.InvalidYamlState;

    pub fn parse(storage: *document.Storage, input: []const u8, offset: *?usize) !document.Parsed {
        var parser = Parser{ .storage = storage, .input = input, .next = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) 3 else 0, .quoted_only = findQuotedOnly(input, 0) };
        return parser.parse() catch |err| {
            // Allocation failures have no input position, so the offset stays unset for them.
            if (err != error.OutOfMemory) offset.* = parser.errorOffset();
            return err;
        };
    }
});

/// Like `sliceDeserializer`, but records the failing input offset in `diagnostic` when the document does not parse.
pub fn sliceDeserializerWithDiagnostic(
    allocator: Allocator,
    input: []const u8,
    comptime cfg: anytype,
    diagnostic: *diagnostic_mod.Diagnostic,
) !YamlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return YamlDeserializer.init(allocator, input, false, effectiveMaxItems(cfg), diagnostic);
}

pub fn readerDeserializer(allocator: Allocator, reader: *std.Io.Reader, comptime cfg: anytype) !YamlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    const input = try reader.allocRemaining(allocator, .limited(effectiveMaxInputBytes(cfg)));
    errdefer allocator.free(input);
    return YamlDeserializer.init(allocator, input, true, effectiveMaxItems(cfg), null);
}

pub fn sliceDeserializer(allocator: Allocator, input: []const u8, comptime cfg: anytype) !YamlDeserializer {
    comptime meta.checkOptions(ReadConfig, cfg, &.{});
    return YamlDeserializer.init(allocator, input, false, effectiveMaxItems(cfg), null);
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
    defer deserializer.deinit(allocator);
    deserializer.can_borrow_strings = true;
    return typed.readWhole(T, allocator, &deserializer, serde_cfg);
}

/// The entry of a block mapping: its key, and what follows the colon, without the space before it.
const KeyedRest = struct {
    key: StringToken,
    rest: []const u8,
};

/// How an entry of a block mapping begins: with its key and colon on the line, or with `? `.
const Start = union(enum) {
    keyed: KeyedRest,
    explicit,
};

/// A block collection that is being read. The parser keeps them in a stack of its own, so that the depth of a document, which
/// its writer chooses, takes none of the thread's stack. Recursion, also with the leaf steps out
/// of the recursive frame, parses block collections faster but takes 216 KiB of stack or more for 128 block mappings.
const Block = union(enum) {
    mapping: Mapping,
    sequence: Sequence,
};

const Mapping = struct {
    table: *Table,
    indent: usize,
    /// The key of the entry whose value is being read, and the line it stands on.
    key: StringToken = undefined,
    key_line: []const u8 = undefined,
};

const Sequence = struct {
    array: *Array,
    indent: usize,
};

/// A flow collection that is being read, in a stack as a `Block` is.
const Flow = union(enum) {
    sequence: *Array,
    mapping: FlowMapping,
};

const FlowMapping = struct {
    table: *Table,
    /// The key of the entry whose value is being read, and its input offset.
    key: StringToken = undefined,
    key_at: usize = undefined,
};

/// What the line at hand starts, or has behind it: a whole node, or a block collection that the driver has to open.
const BlockStep = union(enum) {
    node: Node,
    mapping: struct { indent: usize, first: Start },
    /// A sequence, by its indentation.
    sequence: usize,
};

/// A value at the start of a text, and the text after it on the line where the value ends, which is the line at hand then.
const Scanned = struct {
    node: Node,
    rest: []const u8,
};

/// A quoted or plain scalar as text, and the text after it, as in `Scanned`.
const ScannedText = struct {
    token: StringToken,
    rest: []const u8,
};

/// A further line of a scalar that goes over more than one line, not yet taken.
const Continuation = struct {
    line: Line,
    /// The input offset at which the line after it starts.
    next: usize,
    /// The blank lines before it.
    blank: usize,
};

const Parser = struct {
    storage: *document.Storage,
    input: []const u8,
    /// The line at hand, the one line of lookahead; null at the end of the input.
    current: ?Line = null,
    /// The input offset at which the line after `current` starts.
    next: usize,
    /// Where the one document is: before its first line or marker, in it, or behind its `...`.
    state: enum { before, started, ended } = .before,
    /// The collections open around the node being read.
    depth: usize = 0,
    /// Input offset of a failure that is not at the line at hand.
    failure_offset: ?usize = null,
    /// The offset of the first character that only a quoted scalar may hold (`quotedOnly`) and that none has held, or the
    /// length of the input. A quoted scalar moves it past itself, so one that stays behind the parser stands outside them.
    quoted_only: usize,

    const Error = Allocator.Error || error{
        DuplicateField,
        UnexpectedToken,
        ExpectedMappingKey,
        InvalidYamlCharacter,
        InvalidYamlIndentation,
        InvalidYamlString,
        InvalidYamlEscape,
        InvalidBytes,
        InvalidYamlFlowSequence,
        InvalidYamlFlowMapping,
        UnsupportedYamlFeature,
        YamlNestingTooDeep,
        InvalidNumber,
        TooManyItems,
    };

    /// Input offset of the failure: the one that was set, or else the line being parsed, or the end of input once all lines are
    /// consumed.
    fn errorOffset(self: *const Parser) usize {
        if (self.failure_offset) |offset| return offset;
        const line = self.current orelse return self.input.len;
        return self.offsetOf(line.content);
    }

    /// Where `text`, a slice of the input, starts in it.
    fn offsetOf(self: *const Parser, text: []const u8) usize {
        return @intFromPtr(text.ptr) - @intFromPtr(self.input.ptr);
    }

    fn parse(self: *Parser) Error!document.Parsed {
        try self.advance();
        const parsed: document.Parsed = if (self.current == null) .{ .root = .null, .empty = true } else .{ .root = try self.parseBlock() };
        // A line that no node took is misplaced, or continues a scalar that a comment ended.
        if (self.current != null) return error.InvalidYamlIndentation;
        if (self.quoted_only != self.input.len) {
            self.failure_offset = self.quoted_only;
            return error.InvalidYamlCharacter;
        }
        return parsed;
    }

    /// The node that starts on the line at hand, the root.
    fn parseBlock(self: *Parser) Error!Node {
        var open: [document.max_nesting]Block = undefined;
        var step = try self.readNode(0);
        while (true) step = switch (step) {
            .node => |node| blk: {
                if (self.depth == 0) return node;
                break :blk switch (open[self.depth - 1]) {
                    .mapping => |*mapping| try self.readEntries(mapping, .{ .value = node }),
                    .sequence => |*sequence| try self.readItems(sequence, node),
                };
            },
            .mapping => |mapping| try self.openMapping(&open, mapping.indent, mapping.first),
            .sequence => |indent| try self.openSequence(&open, indent),
        };
    }

    /// Reads the node that starts on the line at hand, when it is a scalar or a flow collection. Of a block collection it says
    /// only how it starts, and the line stays at hand. A scalar that goes over more than one line has its further lines
    /// indented by at least `min_indent`.
    inline fn readNode(self: *Parser, min_indent: usize) Error!BlockStep {
        const line = self.current.?;
        const value = switch (line.content[0]) {
            // A block scalar and a tagged one are no keys.
            '|', '>', '!' => try self.parseInlineValue(line.content, min_indent),
            // A quoted scalar is a key when its colon follows on the line where it starts, and a value otherwise.
            '"', '\'' => blk: {
                const quoted = try self.parseQuoted(line.content, min_indent);
                if (self.current.?.content.ptr == line.content.ptr) {
                    if (entryRest(quoted.rest)) |rest| return .{ .mapping = .{ .indent = line.indent, .first = .{ .keyed = .{ .key = quoted.token, .rest = rest } } } };
                }
                try checkTrailing(quoted.rest);
                break :blk Node{ .string = quoted.token };
            },
            else => blk: {
                if (isSequenceLine(line.content)) return .{ .sequence = line.indent };
                if (isExplicitKeyLine(line.content)) return .{ .mapping = .{ .indent = line.indent, .first = .explicit } };
                try checkStart(line.content, .block);
                if (try self.splitEntry(line.content)) |first| return .{ .mapping = .{ .indent = line.indent, .first = .{ .keyed = first } } };
                break :blk try self.parseInlineValue(line.content, min_indent);
            },
        };
        try self.advance();
        return .{ .node = value };
    }

    fn enter(self: *Parser) Error!void {
        if (self.depth == document.max_nesting) return error.YamlNestingTooDeep;
        self.depth += 1;
    }

    /// Counts a block collection, which starts at the line at hand.
    fn enterBlock(self: *Parser) Error!void {
        if (!self.current.?.opens_block) return error.InvalidYamlIndentation;
        try self.enter();
    }

    fn openMapping(self: *Parser, open: *[document.max_nesting]Block, indent: usize, first: Start) Error!BlockStep {
        try self.enterBlock();
        const block = &open[self.depth - 1];
        block.* = .{ .mapping = .{ .table = try self.storage.newTable(), .indent = indent } };
        return self.readEntries(&block.mapping, .{ .first = first });
    }

    /// Reads entries of `mapping`, from its first or behind the nested `value` of the one before, up to the next block
    /// collection or to the end.
    inline fn readEntries(self: *Parser, mapping: *Mapping, from: union(enum) { first: Start, value: Node }) Error!BlockStep {
        const indent = mapping.indent;
        var next: ?Start = switch (from) {
            .first => |first| first,
            .value => |value| try self.addEntry(mapping, value),
        };
        while (next) |entry| {
            mapping.key_line = self.current.?.content;
            const inline_value = switch (entry) {
                .keyed => |keyed| blk: {
                    mapping.key = keyed.key;
                    break :blk try self.parseEntryValue(indent, keyed.rest);
                },
                .explicit => blk: {
                    mapping.key = try self.parseExplicitKey(indent);
                    break :blk try self.parseExplicitValue(indent);
                },
            };
            const value = inline_value orelse switch (try self.readNode(indent + 1)) {
                .node => |node| node,
                else => |collection| return collection,
            };
            next = try self.addEntry(mapping, value);
        }

        self.depth -= 1;
        return .{ .node = .{ .table = mapping.table } };
    }

    /// Adds the entry of `mapping.key`, and returns how the next one begins, or null when the mapping ends.
    inline fn addEntry(self: *Parser, mapping: *const Mapping, value: Node) Error!?Start {
        self.storage.addEntry(mapping.table, mapping.key, value) catch |err| {
            // The error is at the repeated key, not behind its value.
            self.failure_offset = self.offsetOf(mapping.key_line);
            return err;
        };

        const line = self.current orelse return null;
        if (line.indent != mapping.indent or isSequenceLine(line.content)) return null;
        if (isExplicitKeyLine(line.content)) return .explicit;
        try checkStart(line.content, .block);
        if (try self.splitEntry(line.content)) |keyed| return .{ .keyed = keyed };
        // A collection here is a key, which `scanValue` refuses as one, or else a line that no node takes.
        if (line.content[0] == '[' or line.content[0] == '{') _ = try self.scanValue(line.content, mapping.indent + 1);
        return null;
    }

    /// The key behind the `?` of the line at hand, which is a scalar.
    fn parseExplicitKey(self: *Parser, indent: usize) Error!StringToken {
        const line = self.current.?;
        const rest = trimStart(line.content[1..]);
        if (rest.len == 0 or rest[0] == '#') {
            try self.advance();
            const next = self.current orelse return error.ExpectedMappingKey;
            if (next.indent < indent or (next.indent == indent and !isSequenceLine(next.content))) return error.ExpectedMappingKey;
        } else {
            self.enterRest(indent, line.content, rest);
        }

        const content = self.current.?.content;
        // A collection as a key.
        if (isSequenceLine(content) or content[0] == '[' or content[0] == '{') return error.UnsupportedYamlFeature;
        const key = if (isBlockHeader(content)) try self.parseBlockScalar(content, indent + 1) else blk: {
            try checkStart(content, .block);
            const scalar = switch (content[0]) {
                '"', '\'' => quoted: {
                    const quoted = try self.parseQuoted(content, indent + 1);
                    if (entryRest(quoted.rest) != null) return error.UnsupportedYamlFeature;
                    break :quoted quoted;
                },
                else => plain: {
                    if (try self.splitEntry(content) != null) return error.UnsupportedYamlFeature;
                    break :plain try self.parsePlain(content, .block, indent + 1);
                },
            };
            try checkTrailing(scalar.rest);
            break :blk scalar.token;
        };
        try self.advance();
        return key;
    }

    /// The value of an entry that began with `? `: what follows the `:` at the column of the `?`, and `.null` without one. As
    /// `parseEntryValue`, null for a nested node.
    fn parseExplicitValue(self: *Parser, indent: usize) Error!?Node {
        const line = self.current orelse return .null;
        if (line.indent != indent or line.content[0] != ':' or !endsToken(line.content, 1)) return .null;
        const rest = trimStart(line.content[1..]);
        if (rest.len == 0 or rest[0] == '#') return self.parseEntryValue(indent, rest);
        self.enterRest(indent, line.content, rest);
        return null;
    }

    /// The value of the entry of a mapping at `indent`, whose colon is followed by `rest`: null when it is the node on the
    /// lines below, which `readNode` reads.
    inline fn parseEntryValue(self: *Parser, indent: usize, rest: []const u8) Error!?Node {
        if (rest.len != 0 and rest[0] != '#') {
            const value = try self.parseInlineValue(rest, indent + 1);
            try self.advance();
            return value;
        }

        // The block below: more indented, or a sequence at the key's own column.
        try self.advance();
        if (self.current) |next| {
            if (next.indent > indent or (next.indent == indent and isSequenceLine(next.content))) return null;
        }
        return .null;
    }

    fn openSequence(self: *Parser, open: *[document.max_nesting]Block, indent: usize) Error!BlockStep {
        try self.enterBlock();
        const block = &open[self.depth - 1];
        block.* = .{ .sequence = .{ .array = try self.storage.newArray(), .indent = indent } };
        return self.readItems(&block.sequence, null);
    }

    /// Reads items of `sequence`, after the nested `item` when there is one, up to the next block collection or to the end.
    inline fn readItems(self: *Parser, sequence: *const Sequence, item: ?Node) Error!BlockStep {
        const indent = sequence.indent;
        if (item) |value| try self.storage.addItem(sequence.array, value);
        while (self.current) |line| {
            if (line.indent != indent or !isSequenceLine(line.content)) break;

            const rest = trimStart(line.content[1..]);
            if (rest.len == 0 or rest[0] == '#') {
                try self.advance();
                const nested = if (self.current) |next| next.indent > indent else false;
                if (!nested) {
                    try self.storage.addItem(sequence.array, .null);
                    continue;
                }
            } else {
                self.enterRest(indent, line.content, rest);
            }
            switch (try self.readNode(indent + 1)) {
                .node => |node| try self.storage.addItem(sequence.array, node),
                else => |collection| return collection,
            }
        }

        self.depth -= 1;
        return .{ .node = .{ .array = sequence.array } };
    }

    /// Makes `rest`, which follows the `-`, `?` or `:` that starts `content`, the line at hand: it is a node at its own column, a
    /// mapping or a sequence too. A block collection has its indentation there, so it opens none when a tab stands before it
    /// (YAML 1.2.2 sections 6.1 and 8.2.1).
    fn enterRest(self: *Parser, indent: usize, content: []const u8, rest: []const u8) void {
        const column = content.len - rest.len;
        var opens = true;
        for (content[1..column]) |char| opens = opens and char != '\t';
        self.current = .{ .indent = indent + column, .content = rest, .opens_block = opens };
    }

    /// The key at the start of `content` and what follows its colon, or null when `content` is not the entry of a mapping.
    inline fn splitEntry(self: *Parser, content: []const u8) Error!?KeyedRest {
        switch (content[0]) {
            '"', '\'' => {
                const quoted = try self.parseQuoted(content, null);
                return .{ .key = quoted.token, .rest = entryRest(quoted.rest) orelse return null };
            },
            '[', '{' => return null,
            else => {},
        }
        for (content, 0..) |char, i| {
            if (char == '#' and i != 0 and isSpace(content[i - 1])) break;
            if (char != ':' or !endsToken(content, i + 1)) continue;
            const key = std.mem.trimEnd(u8, content[0..i], " \t");
            if (key.len == 0) return error.ExpectedMappingKey;
            return .{ .key = .{ .bytes = key, .allocated = false }, .rest = trimStart(content[i + 1 ..]) };
        }
        return null;
    }

    /// The value that the rest of a line is, with nothing but a comment after it.
    inline fn parseInlineValue(self: *Parser, text: []const u8, min_indent: usize) Error!Node {
        const scanned = try self.scanValue(text, min_indent);
        try checkTrailing(scanned.rest);
        return scanned.node;
    }

    /// The value at the start of `text`, which is not empty, in a block collection. It may go on over further lines that are
    /// indented by at least `min_indent`.
    inline fn scanValue(self: *Parser, text: []const u8, min_indent: usize) Error!Scanned {
        if (text[0] != '[' and text[0] != '{') return self.scanScalar(text, .block, min_indent);
        const flow = try self.parseFlow(text, min_indent);
        // A colon behind it in a block makes it a key.
        if (entryRest(flow.rest) != null) return error.UnsupportedYamlFeature;
        return flow;
    }

    /// `scanValue` for a value that starts no flow collection.
    inline fn scanScalar(self: *Parser, text: []const u8, comptime context: Context, min_indent: usize) Error!Scanned {
        switch (text[0]) {
            '|', '>' => if (context == .block) return .{ .node = .{ .string = try self.parseBlockScalar(text, min_indent) }, .rest = "" },
            '!' => if (isBinaryTag(text, context)) return self.parseBinary(text, context, min_indent),
            else => {},
        }
        try checkStart(text, context);
        switch (text[0]) {
            '"', '\'' => {
                const quoted = try self.parseQuoted(text, min_indent);
                return .{ .node = .{ .string = quoted.token }, .rest = quoted.rest };
            },
            // Not a comment, since no white space stands before it: only an item of a flow sequence or a value of a flow
            // mapping can start with one here.
            '#' => return error.InvalidYamlFlowSequence,
            else => {},
        }

        const plain = try self.parsePlain(text, context, min_indent);
        const node: Node = switch (classifyScalar(plain.token.bytes)) {
            .null => .null,
            .bool => |value| .{ .bool = value },
            .bool_word => |value| .{ .bool_word = .{ .text = plain.token.bytes, .value = value } },
            .integer => |value| .{ .integer = value },
            .float => .{ .float = plain.token.bytes },
            .float_word => |value| .{ .float_word = value },
            .integer_overflow => return error.InvalidNumber,
            .string => .{ .string = plain.token },
        };
        return .{ .node = node, .rest = plain.rest };
    }

    /// The scalar behind the `!!binary` that starts `text`, on its line or on a further one, decoded. Without one it is empty.
    fn parseBinary(self: *Parser, text: []const u8, comptime context: Context, min_indent: usize) Error!Scanned {
        const rest = try self.flowSpace(text[binary_tag.len..], min_indent);
        const empty: Node = .{ .binary = .{ .bytes = "", .allocated = false } };
        if (rest.len == 0 or (context == .flow and (rest[0] == ',' or rest[0] == ']' or rest[0] == '}'))) return .{ .node = empty, .rest = rest };
        // The tag names the type of a scalar: a collection has another, and a key is text.
        if (rest[0] == '[' or rest[0] == '{') return error.UnsupportedYamlFeature;
        const scalar: ScannedText = if (context == .block and isBlockHeader(rest))
            .{ .token = try self.parseBlockScalar(rest, min_indent), .rest = "" }
        else blk: {
            if (context == .block and isSequenceLine(rest)) return error.UnsupportedYamlFeature;
            try checkStart(rest, context);
            if (rest[0] == '"' or rest[0] == '\'') {
                const quoted = try self.parseQuoted(rest, min_indent);
                if (context == .block and entryRest(quoted.rest) != null) return error.UnsupportedYamlFeature;
                break :blk quoted;
            }
            if (context == .block and try self.splitEntry(rest) != null) return error.UnsupportedYamlFeature;
            break :blk try self.parsePlain(rest, context, min_indent);
        };
        return .{ .node = .{ .binary = try self.decodeBase64(scalar.token) }, .rest = scalar.rest };
    }

    /// The bytes that the base64 of `token` stands for, without its white space. The text, when the storage keeps it, is its
    /// latest string, and goes.
    fn decodeBase64(self: *Parser, token: StringToken) Error!StringToken {
        const decoder = comptime std.base64.standard.decoderWithIgnore(" \t\r\n");
        const allocator = self.storage.allocator;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.resize(allocator, decoder.calcSizeUpperBound(token.bytes.len));
        out.items.len = decoder.decode(out.items, token.bytes) catch return error.InvalidBytes;
        if (token.allocated) self.storage.dropLatest();
        return .{ .bytes = try self.storage.keep(&out), .allocated = true };
    }

    /// The plain scalar at the start of `first`, borrowed from the input unless it goes over more than one line. It goes on
    /// while a further line is indented by at least `min_indent` and no comment ended it; the line breaks are folded.
    inline fn parsePlain(self: *Parser, first: []const u8, comptime context: Context, min_indent: usize) Error!ScannedText {
        const head = std.mem.trimEnd(u8, first[0..try plainEnd(first, context)], " \t");
        const rest = first[head.len..];
        if (rest.len == 0 and self.mayGoOn(min_indent)) return self.parseFurtherLines(head, context, min_indent);
        return .{ .token = .{ .bytes = head, .allocated = false }, .rest = rest };
    }

    /// Whether the next line is indented enough, or has to be read to tell: most lines that end a scalar are seen here.
    inline fn mayGoOn(self: *const Parser, min_indent: usize) bool {
        const input = self.input;
        var at = self.next;
        const least = at + min_indent;
        while (at < least and at < input.len and input[at] == ' ') : (at += 1) {}
        if (at >= input.len) return false;
        return at >= least or switch (input[at]) {
            '\t', '\r', '\n' => true,
            else => false,
        };
    }

    /// The plain scalar that starts with `head`, which ends its line.
    noinline fn parseFurtherLines(self: *Parser, head: []const u8, comptime context: Context, min_indent: usize) Error!ScannedText {
        var rest = head[head.len..];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.storage.allocator);
        while (rest.len == 0) {
            const next = try self.peekLine(min_indent) orelse break;
            const content = next.line.content;
            if (content[0] == '#') break;
            const piece = std.mem.trimEnd(u8, content[0..try plainEnd(content, context)], " \t");
            // In a flow collection, a line may start with what ends the scalar.
            if (piece.len == 0) break;
            if (out.items.len == 0) try out.appendSlice(self.storage.allocator, head);
            self.take(next);
            try self.fold(&out, next.blank);
            try out.appendSlice(self.storage.allocator, piece);
            rest = content[piece.len..];
        }
        const token: StringToken = if (out.items.len == 0) .{ .bytes = head, .allocated = false } else .{ .bytes = try self.storage.keep(&out), .allocated = true };
        return .{ .token = token, .rest = rest };
    }

    /// A line break inside a plain or quoted scalar is a space, and the blank lines behind it are as many line breaks.
    fn fold(self: *Parser, out: *std.ArrayList(u8), blank: usize) Allocator.Error!void {
        if (blank == 0) return out.append(self.storage.allocator, ' ');
        try out.appendNTimes(self.storage.allocator, '\n', blank);
    }

    /// The next line that has more than white space, when it is indented by at least `min_indent` spaces and is no document
    /// marker; null otherwise. It is only looked at: `take` makes it the line at hand.
    fn peekLine(self: *Parser, min_indent: usize) Error!?Continuation {
        const input = self.input;
        var start = self.next;
        var blank: usize = 0;
        while (start < input.len) : (blank += 1) {
            var indent: usize = 0;
            while (start + indent < input.len and input[start + indent] == ' ') : (indent += 1) {}
            const end = try self.lineEnd(start);
            const next = afterBreak(input, end);
            const content = std.mem.trim(u8, input[start + indent .. end], " \t");
            if (content.len != 0) {
                if (indent < min_indent) return null;
                if (indent == 0 and (isMarker(input[start..end], "---") or isMarker(input[start..end], "..."))) return null;
                return .{ .line = .{ .indent = indent, .content = content }, .next = next, .blank = blank };
            }
            start = next;
        }
        return null;
    }

    fn take(self: *Parser, continuation: Continuation) void {
        self.current = continuation.line;
        self.next = continuation.next;
    }

    /// The block scalar with the header `header`, whose further lines are indented by at least `min_indent`. Its content is
    /// indented as its first line that is not blank is, or by the indicator of the header from the parent's column.
    fn parseBlockScalar(self: *Parser, header: []const u8, min_indent: usize) Error!StringToken {
        const folded = header[0] == '>';
        var chomping: enum { clip, strip, keep } = .clip;
        var indent: ?usize = null;
        var rest = header[1..];
        while (rest.len != 0) : (rest = rest[1..]) {
            switch (rest[0]) {
                '-', '+' => |sign| if (chomping == .clip) {
                    chomping = if (sign == '-') .strip else .keep;
                    continue;
                },
                // The indicator counts from the parent's column, `min_indent - 1`, and from column 0 for the root. YAML 1.2.2
                // puts the root at column -1 (9.1), but PyYAML, go-yaml and js-yaml count from 0 and write it so for a root
                // string that starts with a space or a line break.
                '1'...'9' => |digit| if (indent == null) {
                    indent = (min_indent -| 1) + (digit - '0');
                    continue;
                },
                else => {},
            }
            break;
        }
        try checkTrailing(rest);

        const input = self.input;
        const allocator = self.storage.allocator;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        // The blank lines that have a break, since the last line with content or since the header.
        var blank: usize = 0;
        // The most spaces on a blank line, which no first line may have less than.
        var widest_blank: usize = 0;
        var content_seen = false;
        var more_indented = false;
        var broken = false;
        var start = self.next;
        while (start < input.len) {
            const end = try self.lineEnd(start);
            const line = input[start..end];
            var spaces: usize = 0;
            while (spaces < line.len and line[spaces] == ' ') : (spaces += 1) {}
            const is_blank = spaces == line.len and (indent == null or spaces <= indent.?);
            if (is_blank) {
                widest_blank = @max(widest_blank, spaces);
                blank += @intFromBool(end < input.len);
            } else {
                if (spaces < indent orelse min_indent) {
                    // A line of white space that holds a tab is no line of the scalar, and nothing else may end it (8.1.1.2).
                    if (spaces < line.len and std.mem.trimStart(u8, line[spaces..], " \t").len == 0) {
                        self.failure_offset = start + spaces;
                        return error.InvalidYamlIndentation;
                    }
                    break;
                }
                if (spaces == 0 and (isMarker(line, "---") or isMarker(line, "..."))) break;
                if (indent == null) {
                    if (widest_blank > spaces) {
                        self.failure_offset = start + spaces;
                        return error.InvalidYamlIndentation;
                    }
                    indent = spaces;
                }
                const content = line[indent.?..];
                // A folded scalar keeps the breaks around a line that starts with white space.
                const more = folded and isSpace(content[0]);
                if (!content_seen) {
                    try out.appendNTimes(allocator, '\n', blank);
                } else if (!folded or more or more_indented) {
                    try out.appendNTimes(allocator, '\n', blank + 1);
                } else {
                    try self.fold(&out, blank);
                }
                try out.appendSlice(allocator, content);
                content_seen = true;
                more_indented = more;
                broken = end < input.len;
                blank = 0;
            }
            start = afterBreak(input, end);
            self.next = start;
        }

        // Clip keeps the break of the last line, and keep the blank lines behind it too.
        if (broken and chomping != .strip) try out.append(allocator, '\n');
        if (chomping == .keep) try out.appendNTimes(allocator, '\n', blank);
        return .{ .bytes = try self.storage.keep(&out), .allocated = true };
    }

    /// The flow collection that `text` starts, and the text after it.
    fn parseFlow(self: *Parser, text: []const u8, min_indent: usize) Error!Scanned {
        var open: [document.max_nesting]Flow = undefined;
        // The block collections around it.
        const outside = self.depth;
        var rest = text;
        while (true) {
            // `rest` starts with the `[` or `{` of one more collection.
            try self.enter();
            open[self.depth - outside - 1] = if (rest[0] == '[') .{ .sequence = try self.storage.newArray() } else .{ .mapping = .{ .table = try self.storage.newTable() } };
            rest = try self.flowSpace(rest[1..], min_indent);

            // Reads the open collections, until `rest` starts one more.
            read: while (true) {
                const node: Node = switch (open[self.depth - outside - 1]) {
                    .sequence => |array| items: while (true) {
                        if (rest.len == 0) return error.InvalidYamlFlowSequence;
                        if (rest[0] == ']') break :items .{ .array = array };
                        if (rest[0] == ',') return error.InvalidYamlFlowSequence;
                        if (rest[0] == '[' or rest[0] == '{') break :read;
                        rest = try self.addFlowItem(array, try self.scanScalar(rest, .flow, min_indent), min_indent);
                    },
                    .mapping => |*mapping| entries: while (true) {
                        if (rest.len == 0) return error.InvalidYamlFlowMapping;
                        if (rest[0] == '}') break :entries .{ .table = mapping.table };
                        if (rest[0] == ',') return error.InvalidYamlFlowMapping;
                        // `? ` before a key says no more than the key itself does here.
                        if (rest[0] == '?' and endsIndicator(rest, 1, .flow)) {
                            rest = try self.flowSpace(rest[1..], min_indent);
                            if (rest.len == 0) return error.InvalidYamlFlowMapping;
                        }

                        mapping.key_at = self.offsetOf(rest);
                        const quoted = rest[0] == '"' or rest[0] == '\'';
                        const key = try self.parseFlowKey(rest, min_indent);
                        mapping.key = key.token;
                        rest = try self.flowSpace(key.rest, min_indent);

                        var value: Node = .null;
                        // The colon after a quoted key needs no space, as in JSON.
                        if (rest.len != 0 and rest[0] == ':' and (quoted or endsIndicator(rest, 1, .flow))) {
                            rest = try self.flowSpace(rest[1..], min_indent);
                            if (rest.len != 0 and rest[0] != ',' and rest[0] != '}') {
                                if (rest[0] == '#') return error.InvalidYamlFlowMapping;
                                if (rest[0] == '[' or rest[0] == '{') break :read;
                                const scanned = try self.scanScalar(rest, .flow, min_indent);
                                value = scanned.node;
                                rest = try self.flowSpace(scanned.rest, min_indent);
                            }
                        }
                        rest = try self.addFlowEntry(mapping, value, rest, min_indent);
                    },
                };

                // The collection ends at the bracket that `rest` starts with, and is a node of the one around it.
                self.depth -= 1;
                const after = rest[1..];
                if (self.depth == outside) return .{ .node = node, .rest = after };
                rest = switch (open[self.depth - outside - 1]) {
                    .sequence => |array| try self.addFlowItem(array, .{ .node = node, .rest = after }, min_indent),
                    .mapping => |*mapping| try self.addFlowEntry(mapping, node, try self.flowSpace(after, min_indent), min_indent),
                };
            }
        }
    }

    /// Adds `item`, and returns what follows it and its comma: the next item, or the `]`.
    inline fn addFlowItem(self: *Parser, array: *Array, item: Scanned, min_indent: usize) Error![]const u8 {
        try self.storage.addItem(array, item.node);

        const rest = try self.flowSpace(item.rest, min_indent);
        if (rest.len == 0) return error.InvalidYamlFlowSequence;
        return switch (rest[0]) {
            ',' => self.flowSpace(rest[1..], min_indent),
            ']' => rest,
            // A pair, as in `[a: 1]`.
            ':' => error.UnsupportedYamlFeature,
            else => error.InvalidYamlFlowSequence,
        };
    }

    /// Adds the entry of `mapping.key`, and returns what follows it and its comma, from `rest` on: the next key, or the `}`.
    inline fn addFlowEntry(self: *Parser, mapping: *const FlowMapping, value: Node, rest: []const u8, min_indent: usize) Error![]const u8 {
        self.storage.addEntry(mapping.table, mapping.key, value) catch |err| {
            self.failure_offset = mapping.key_at;
            return err;
        };

        if (rest.len == 0) return error.InvalidYamlFlowMapping;
        return switch (rest[0]) {
            ',' => self.flowSpace(rest[1..], min_indent),
            '}' => rest,
            else => error.InvalidYamlFlowMapping,
        };
    }

    fn parseFlowKey(self: *Parser, text: []const u8, min_indent: usize) Error!ScannedText {
        switch (text[0]) {
            '"', '\'' => return self.parseQuoted(text, min_indent),
            // A collection as a key.
            '[', '{' => return error.UnsupportedYamlFeature,
            '#' => return error.InvalidYamlFlowMapping,
            // Behind `? `: the loop has taken these everywhere else.
            ',', '}' => return error.ExpectedMappingKey,
            ':' => if (endsIndicator(text, 1, .flow)) return error.ExpectedMappingKey,
            else => {},
        }
        try checkStart(text, .flow);
        return self.parsePlain(text, .flow, min_indent);
    }

    /// What follows the white space, the comments and the line breaks at the start of `text`, in a flow collection whose
    /// further lines are indented by at least `min_indent`. Its line is the line at hand then. It is empty when no line
    /// that may hold it follows.
    fn flowSpace(self: *Parser, text: []const u8, min_indent: usize) Error![]const u8 {
        var rest = trimStart(text);
        while (rest.len == 0 or (rest[0] == '#' and self.startsComment(rest))) {
            // A comment line may be at any column.
            const next = try self.peekLine(0) orelse return "";
            if (next.line.indent < min_indent and next.line.content[0] != '#') return "";
            self.take(next);
            rest = next.line.content;
        }
        return rest;
    }

    /// Whether white space or a line break stands before the `#` that starts `text`.
    fn startsComment(self: *const Parser, text: []const u8) bool {
        const at = self.offsetOf(text);
        return at == 0 or std.ascii.isWhitespace(self.input[at - 1]);
    }

    /// The quoted string at the start of `first`, borrowed from the input unless it has an escape or goes over more than one
    /// line. Its further lines are indented by at least `min_indent`; with null it has to close on its line.
    fn parseQuoted(self: *Parser, first: []const u8, min_indent: ?usize) Error!ScannedText {
        const quote = first[0];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.storage.allocator);
        var text = first;
        var index: usize = 1;
        var chunk_start: usize = 1;
        while (true) {
            // A `\` that ends a line in double quotes joins the lines.
            var joined = false;
            while (index < text.len) {
                const char = text[index];
                if (quote == '\'' and char == '\'' and index + 1 < text.len and text[index + 1] == '\'') {
                    try out.appendSlice(self.storage.allocator, text[chunk_start .. index + 1]);
                    index += 2;
                    chunk_start = index;
                } else if (char == quote) {
                    var token: StringToken = undefined;
                    // A further line starts its chunk at 0, and each escape ends one past 1.
                    if (chunk_start == 1) {
                        token = .{ .bytes = text[1..index], .allocated = false };
                    } else {
                        try out.appendSlice(self.storage.allocator, text[chunk_start..index]);
                        token = .{ .bytes = try self.storage.keep(&out), .allocated = true };
                    }
                    // Its quotes are at `first` and here.
                    const end = self.offsetOf(text) + index;
                    if (self.quoted_only >= self.offsetOf(first) and self.quoted_only < end) self.quoted_only = findQuotedOnly(self.input, end);
                    return .{ .token = token, .rest = text[index + 1 ..] };
                } else if (quote == '"' and char == '\\') {
                    try out.appendSlice(self.storage.allocator, text[chunk_start..index]);
                    chunk_start = index;
                    if (index + 1 < text.len) {
                        index = try self.appendEscape(&out, text, index + 1);
                    } else {
                        // The line was trimmed: a space or tab that the input has here is what the `\` escapes.
                        const after = self.offsetOf(text) + text.len;
                        index = text.len;
                        if (after < self.input.len and isSpace(self.input[after])) {
                            try out.append(self.storage.allocator, self.input[after]);
                        } else {
                            joined = true;
                            break;
                        }
                    }
                    chunk_start = index;
                } else {
                    index += 1;
                }
            }

            const next = try self.peekLine(min_indent orelse return error.InvalidYamlString) orelse return error.InvalidYamlString;
            self.take(next);
            if (joined) {
                try out.appendNTimes(self.storage.allocator, '\n', next.blank);
            } else {
                try out.appendSlice(self.storage.allocator, text[chunk_start..]);
                try self.fold(&out, next.blank);
            }
            text = next.line.content;
            index = 0;
            chunk_start = 0;
        }
    }

    /// Appends what the escape at `text[start]`, after the backslash, stands for, and returns the index after it.
    fn appendEscape(self: *Parser, out: *std.ArrayList(u8), text: []const u8, start: usize) Error!usize {
        if (start >= text.len) return error.InvalidYamlEscape;
        var index = start + 1;
        const codepoint: u32 = switch (text[start]) {
            '0' => 0,
            'a' => 0x07,
            'b' => 0x08,
            't', '\t' => '\t',
            'n' => '\n',
            'v' => 0x0b,
            'f' => 0x0c,
            'r' => '\r',
            'e' => 0x1b,
            ' ', '"', '/', '\\' => text[start],
            'N' => 0x85,
            '_' => 0xa0,
            'L' => 0x2028,
            'P' => 0x2029,
            'x', 'u', 'U' => |kind| blk: {
                const digits: usize = switch (kind) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                if (digits > text.len - index) return error.InvalidYamlEscape;
                var value: u32 = 0;
                for (text[index..][0..digits]) |digit| {
                    value = value << 4 | (std.fmt.charToDigit(digit, 16) catch return error.InvalidYamlEscape);
                }
                index += digits;
                break :blk value;
            },
            else => return error.InvalidYamlEscape,
        };
        // A surrogate and a value above U+10FFFF are no characters.
        var utf8: [4]u8 = undefined;
        const scalar = std.math.cast(u21, codepoint) orelse return error.InvalidYamlEscape;
        const len = std.unicode.utf8Encode(scalar, &utf8) catch return error.InvalidYamlEscape;
        try out.appendSlice(self.storage.allocator, utf8[0..len]);
        return index;
    }

    /// Makes the next line with content the line at hand: blank lines, comment lines and the markers of the one document are
    /// taken on the way.
    inline fn advance(self: *Parser) Error!void {
        while (try self.nextLine()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t");

            var indent: usize = 0;
            while (indent < line.len and line[indent] == ' ') : (indent += 1) {}
            if (indent == line.len) continue;
            if (line[indent] == '\t') {
                // A tab may stand before a comment (6.6), and nothing else is indented by one.
                if (trimStart(line[indent..])[0] == '#') continue;
                self.failure_offset = self.offsetOf(line) + indent;
                return error.InvalidYamlIndentation;
            }
            const content = line[indent..];
            if (content[0] == '#') continue;

            errdefer self.failure_offset = self.offsetOf(content);
            if (indent == 0) {
                // A directive.
                if (content[0] == '%') return error.UnsupportedYamlFeature;
                if (isMarker(content, "---")) {
                    // A second document.
                    if (self.state != .before) return error.UnsupportedYamlFeature;
                    self.state = .started;
                    if (isComment(content[3..])) continue;
                    // The document's node starts on the marker's line. A block collection starts on a line of its own.
                    self.current = .{ .indent = indent, .content = trimStart(content[3..]), .opens_block = false };
                    return;
                }
                if (isMarker(content, "...")) {
                    if (!isComment(content[3..])) return error.UnsupportedYamlFeature;
                    self.state = .ended;
                    continue;
                }
            }
            if (self.state == .ended) return error.UnsupportedYamlFeature;
            self.state = .started;

            self.current = .{ .indent = indent, .content = content };
            return;
        }
        self.current = null;
    }

    /// The next physical line of the input, without its break, and null at the end. A control character other than a tab is
    /// refused.
    inline fn nextLine(self: *Parser) Error!?[]const u8 {
        const input = self.input;
        const start = self.next;
        if (start >= input.len) return null;
        const end = try self.lineEnd(start);
        self.next = afterBreak(input, end);
        return input[start..end];
    }

    /// Where the line that starts at `start` ends: at its break, or at the end of the input. A C0 control character other than
    /// a tab is refused.
    inline fn lineEnd(self: *Parser, start: usize) Error!usize {
        const input = self.input;
        var end = findControl(input, start);
        while (end < input.len and input[end] != '\n' and input[end] != '\r') : (end = findControl(input, end + 1)) {
            if (input[end] != '\t') {
                self.failure_offset = end;
                return error.InvalidYamlCharacter;
            }
        }
        return end;
    }
};

/// Where the line after the one that ends at `end` starts. CRLF is one break.
inline fn afterBreak(input: []const u8, end: usize) usize {
    return end + 1 + @intFromBool(end + 1 < input.len and input[end] == '\r' and input[end + 1] == '\n');
}

/// The index of the first C0 control character at or after `from`, or the length of `bytes`.
fn findControl(bytes: []const u8, from: usize) usize {
    var index = from;
    if (std.simd.suggestVectorLength(u8)) |len| {
        while (index + len <= bytes.len) : (index += len) {
            const chunk: @Vector(len, u8) = bytes[index..][0..len].*;
            const found: @Int(.unsigned, len) = @bitCast(chunk < @as(@Vector(len, u8), @splat(' ')));
            if (found != 0) return index + @ctz(found);
        }
    }
    while (index < bytes.len and bytes[index] >= ' ') index += 1;
    return index;
}

/// A character that a scalar holds only as an escape, or only in quotes: its code point, and the bytes of it.
pub const Character = struct {
    codepoint: u21,
    len: usize = 1,
};

/// The character at the start of the UTF-8 text `text` that a YAML stream holds raw only in a quoted scalar: DEL, a C1 control
/// but NEL, U+FFFE or U+FFFF, or null. YAML 1.2.2 section 5.1 leaves them out of the printable characters and lets a quoted
/// scalar hold any character but a C0 control, as JSON strings do. The reader and the writer both ask this.
pub fn quotedOnly(text: []const u8) ?Character {
    switch (text[0]) {
        0x7f => return .{ .codepoint = 0x7f },
        0xc2 => if (text[1] <= 0x9f and text[1] != 0x85) return .{ .codepoint = text[1], .len = 2 },
        0xef => if (text[1] == 0xbf and (text[2] == 0xbe or text[2] == 0xbf)) return .{ .codepoint = 0xff40 + @as(u21, text[2]), .len = 3 },
        else => {},
    }
    return null;
}

/// The index of the first character at or after `from` for which `quotedOnly` is not null, or the length of `bytes`.
fn findQuotedOnly(bytes: []const u8, from: usize) usize {
    var index = from;
    if (std.simd.suggestVectorLength(u8)) |len| {
        while (index + len <= bytes.len) : (index += len) {
            const chunk: @Vector(len, u8) = bytes[index..][0..len].*;
            // The first bytes that such a character can have.
            const first = (chunk == @as(@Vector(len, u8), @splat(0x7f))) | (chunk == @as(@Vector(len, u8), @splat(0xc2))) | (chunk == @as(@Vector(len, u8), @splat(0xef)));
            var found: @Int(.unsigned, len) = @bitCast(first);
            while (found != 0) : (found &= found - 1) {
                const at = index + @ctz(found);
                if (quotedOnly(bytes[at..]) != null) return at;
            }
        }
    }
    while (index < bytes.len and quotedOnly(bytes[index..]) == null) index += 1;
    return index;
}

const Context = enum { block, flow };

/// Where the plain scalar that starts `text` ends on its line: at a comment, at what ends it in a flow collection, or at the end.
inline fn plainEnd(text: []const u8, comptime context: Context) error{UnexpectedToken}!usize {
    var end: usize = 0;
    while (end < text.len) : (end += 1) {
        const char = text[end];
        if (char == '#' and end != 0 and isSpace(text[end - 1])) break;
        if (context == .flow and isFlowIndicator(char)) break;
        if (char != ':') continue;
        if (context == .block) {
            if (endsToken(text, end + 1)) return error.UnexpectedToken;
        } else if (endsIndicator(text, end + 1, .flow)) break;
    }
    return end;
}

/// What follows the colon of an entry whose quoted key `rest` follows, or null when no colon is there.
fn entryRest(rest: []const u8) ?[]const u8 {
    const after = trimStart(rest);
    if (after.len == 0 or after[0] != ':' or !endsToken(after, 1)) return null;
    return trimStart(after[1..]);
}

/// Refuses anything but a comment, apart from white space, in `rest`, which follows a value on its line.
fn checkTrailing(rest: []const u8) error{UnexpectedToken}!void {
    if (rest.len == 0) return;
    const after = trimStart(rest);
    if (after.len == rest.len or after[0] != '#') return error.UnexpectedToken;
}

/// Refuses a node that starts with an indicator of YAML that this reader does not take. A plain scalar starts with none of
/// them, apart from a `-`, `?` or `:` for which `endsIndicator` is false.
inline fn checkStart(text: []const u8, comptime context: Context) error{ UnsupportedYamlFeature, UnexpectedToken }!void {
    switch (text[0]) {
        '&', '*', '!', '|', '>', '%', '@', '`' => return error.UnsupportedYamlFeature,
        '?' => if (endsIndicator(text, 1, context)) return error.UnsupportedYamlFeature,
        ',', ']', '}' => return error.UnexpectedToken,
        '-' => if (endsIndicator(text, 1, context)) return error.UnexpectedToken,
        else => {},
    }
}

const binary_tag = "!!binary";

/// Whether `text` starts with the one tag that is read.
fn isBinaryTag(text: []const u8, comptime context: Context) bool {
    return text[0] == '!' and std.mem.startsWith(u8, text, binary_tag) and endsIndicator(text, binary_tag.len, context);
}

fn isExplicitKeyLine(content: []const u8) bool {
    return content[0] == '?' and endsToken(content, 1);
}

fn isBlockHeader(text: []const u8) bool {
    return text[0] == '|' or text[0] == '>';
}

fn isSpace(char: u8) bool {
    return char == ' ' or char == '\t';
}

/// Whether white space or the end of the line is at `index`.
fn endsToken(text: []const u8, index: usize) bool {
    return index >= text.len or isSpace(text[index]);
}

/// Whether the `-`, `?` or `:` before `index` is an indicator and no part of a plain scalar: white space or the end of the
/// line follows it, or in a flow collection a flow indicator.
fn endsIndicator(text: []const u8, index: usize, comptime context: Context) bool {
    return endsToken(text, index) or (context == .flow and isFlowIndicator(text[index]));
}

fn isFlowIndicator(char: u8) bool {
    return switch (char) {
        ',', '[', ']', '{', '}' => true,
        else => false,
    };
}

fn isMarker(content: []const u8, marker: *const [3]u8) bool {
    return std.mem.startsWith(u8, content, marker) and endsToken(content, 3);
}

fn isComment(rest: []const u8) bool {
    const text = trimStart(rest);
    return text.len == 0 or text[0] == '#';
}

fn trimStart(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, " \t");
}

fn effectiveMaxItems(comptime cfg: anytype) usize {
    if (comptime meta.hasField(@TypeOf(cfg), "max_items")) return @field(cfg, "max_items");
    return (ReadConfig{}).max_items;
}

fn effectiveMaxInputBytes(comptime cfg: anytype) usize {
    if (comptime meta.hasField(@TypeOf(cfg), "max_input_bytes")) return @field(cfg, "max_input_bytes");
    return (ReadConfig{}).max_input_bytes;
}

fn isSequenceLine(content: []const u8) bool {
    return content.len != 0 and content[0] == '-' and endsToken(content, 1);
}

/// What a plain scalar is: the one rule for the reader and for the writer's quoting (`yaml.zig` `isPlainScalarString`), so a
/// string that reads back as anything else is quoted. `null` (`null`, `Null`, `NULL`, `~` or nothing), a bool (`true` and
/// `false`, also capitalized and in capitals), a bool word (`y`, `yes`, `on`, `n`, `no`, `off` in any case: a string that a
/// `bool` field also reads), an integer (decimal, or `0x`/`0o`/`0b`, the prefix in lower case and a sign only before `0x` and
/// `0b`: a hex integer is tried first, because its digits include `e` and `E`, which make a decimal text look like a float), a
/// float (a decimal text with `.`, `e` or `E` that `float_text.isDecimal`
/// takes), a float word (the YAML 1.2 core schema's `.inf`, `-.inf`, `+.inf` and `.nan` spellings), or else a string. An
/// integer that does not fit `i128` is no string: the reader refuses it.
pub const Scalar = union(enum) {
    null,
    bool: bool,
    bool_word: bool,
    integer: i128,
    integer_overflow,
    /// A decimal float, which the text itself is.
    float,
    float_word: f64,
    string,
};

pub fn classifyScalar(text: []const u8) Scalar {
    // The first character tells most text apart from all else: a number starts with a digit, a sign or a point, and each word
    // below with one of these letters and is no longer than `false`.
    if (text.len != 0) switch (text[0]) {
        '0'...'9', '+', '-', '.', '~' => {},
        'n', 'N', 't', 'T', 'f', 'F', 'y', 'Y', 'o', 'O' => if (text.len > "false".len) return .string,
        else => return .string,
    };
    if (parseNull(text)) return .null;
    if (parseBool(text)) |value| return .{ .bool = value };
    if (parseBoolWord(text)) |value| return .{ .bool_word = value };
    const digits = withoutSign(text);
    const prefix: u8 = if (digits.len > 2 and digits[0] == '0') digits[1] else 0;
    switch (prefix) {
        // The core schema writes a prefix in lower case, and PyYAML writes the strings `0X1A`, `-0B1` and `+0o7` plain.
        'X', 'O', 'B' => return .string,
        'o' => if (digits.len != text.len) return .string,
        // A hex text is an integer or nothing: `parseFloat` would take `0x1.8`, which YAML does not have.
        'x' => {},
        else => {
            if (specialFloat(text)) |value| return .{ .float_word = value };
            for (text) |char| switch (char) {
                '.', 'e', 'E' => return if (float_text.isDecimal(text)) .float else .string,
                else => {},
            };
        },
    }
    const value = std.fmt.parseInt(i128, text, 0) catch |err| {
        // The overflow may come before the character that makes the text no number.
        return if (err == error.Overflow and isDigits(text)) .integer_overflow else .string;
    };
    return .{ .integer = value };
}

/// Whether `text` is nothing but the digits of an integer, after its sign and base prefix.
fn isDigits(text: []const u8) bool {
    var digits = withoutSign(text);
    var base: u8 = 10;
    if (digits.len > 2 and digits[0] == '0') {
        base = switch (digits[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 10,
        };
        if (base != 10) digits = digits[2..];
    }
    for (digits) |char| {
        if (char != '_') _ = std.fmt.charToDigit(char, base) catch return false;
    }
    return true;
}

/// `text` without a leading `-` or `+`.
fn withoutSign(text: []const u8) []const u8 {
    return if (text.len > 0 and (text[0] == '-' or text[0] == '+')) text[1..] else text;
}

/// `.inf`, `.Inf`, `.INF` with an optional sign, and `.nan`, `.NaN`, `.NAN`: the float words of the YAML 1.2 core schema.
inline fn specialFloat(text: []const u8) ?f64 {
    const infinity = [_][]const u8{ ".inf", ".Inf", ".INF" };
    const not_a_number = [_][]const u8{ ".nan", ".NaN", ".NAN" };
    const negative = text.len > 0 and text[0] == '-';
    for (infinity) |name| if (std.mem.eql(u8, withoutSign(text), name)) return if (negative) -std.math.inf(f64) else std.math.inf(f64);
    // A NaN has no sign.
    for (not_a_number) |name| if (std.mem.eql(u8, text, name)) return std.math.nan(f64);
    return null;
}

fn parseNull(text: []const u8) bool {
    return isOneOf(text, &.{ "", "~", "null", "Null", "NULL" });
}

fn parseBool(text: []const u8) ?bool {
    if (isOneOf(text, &.{ "true", "True", "TRUE" })) return true;
    if (isOneOf(text, &.{ "false", "False", "FALSE" })) return false;
    return null;
}

fn parseBoolWord(text: []const u8) ?bool {
    for ([_][]const u8{ "y", "yes", "on" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    for ([_][]const u8{ "n", "no", "off" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return false;
    return null;
}

fn isOneOf(text: []const u8, words: []const []const u8) bool {
    for (words) |word| if (std.mem.eql(u8, text, word)) return true;
    return false;
}
