//! ZON backend for the typed walk.
//!
//! ZON is Zig's textual object notation. The typed layer still decides which
//! Zig schema is being traversed; this backend only handles ZON syntax,
//! containers, and literal spelling.

const std = @import("std");
const meta = @import("meta.zig");
const bulk = @import("bulk.zig");
const read_impl = @import("zon_read.zig");
const untagged = @import("untagged.zig");

const LowSerializer = std.zon.Serializer;

/// An empty list and a struct without written fields are both `.{}`.
pub const form: untagged.Form = .{ .empty_list_is_empty_object = true };

pub const FieldCase = meta.FieldCase;
pub const ReadConfig = read_impl.ReadConfig;
pub const WriteConfig = struct {
    whitespace: bool = false,
};
pub const ParseError = anyerror;

pub const readerDeserializer = read_impl.readerDeserializer;
pub const sliceDeserializer = read_impl.sliceDeserializer;
pub const deserialize = read_impl.deserialize;
pub const deserializeWith = read_impl.deserializeWith;
pub const parseSlice = read_impl.parseSlice;
pub const parseSliceWith = read_impl.parseSliceWith;

const Container = union(enum) {
    object: LowSerializer.Struct,
    array: LowSerializer.Tuple,
};

pub fn serializer(writer: *std.Io.Writer, comptime cfg: anytype) ZonSerializer(@TypeOf(cfg)) {
    comptime meta.checkOptions(WriteConfig, cfg, &.{});
    return ZonSerializer(@TypeOf(cfg)).init(writer, cfg);
}

pub fn ZonSerializer(comptime Config: type) type {
    return struct {
        low: LowSerializer,
        cfg: Config,
        stack: [128]Container = undefined,
        stack_len: usize = 0,

        const Self = @This();

        pub const form = @import("zon.zig").form;
        pub const identifier_names = true;

        fn init(writer: *std.Io.Writer, cfg: Config) Self {
            return .{
                .low = .{
                    .writer = writer,
                    .options = .{ .whitespace = effectiveWhitespace(cfg) },
                },
                .cfg = cfg,
            };
        }

        pub fn deinit(self: *Self) void {
            _ = self;
        }

        pub fn emitNull(self: *Self) !void {
            _ = self.cfg;
            try self.low.writer.writeAll("null");
        }

        pub fn emitBool(self: *Self, value: bool) !void {
            try self.low.writer.print("{}", .{value});
        }

        pub fn emitInteger(self: *Self, value: anytype) !void {
            try self.low.int(value);
        }

        pub fn emitFloat(self: *Self, value: anytype) !void {
            // std renders into a buffer that holds the digits of any `f64`, and writes `(float)` for a longer text.
            const Held = if (@TypeOf(value) == comptime_float) f128 else @TypeOf(value);
            if (comptime @bitSizeOf(Held) > 64) return writeWideFloat(&self.low, @as(Held, value));
            try self.low.float(value);
        }

        /// A float that reads back as a float: ZON's own form of a whole number is an integer literal.
        pub fn emitFloatAsFloat(self: *Self, value: anytype) !void {
            try self.emitFloat(value);
            // -0 is written `-0.0` already.
            if (std.math.isFinite(value) and @trunc(value) == value and !(value == 0 and std.math.signbit(value))) try self.low.writer.writeAll(".0");
        }

        pub fn emitString(self: *Self, value: []const u8) !void {
            try writeText(&self.low, value);
        }

        pub fn emitBytes(self: *Self, value: []const u8) !void {
            // ZON has no byte-string syntax of its own, but its strings hold any byte, escaped.
            try writeLiteral(self.low.writer, value);
        }

        pub fn emitEnum(self: *Self, comptime Enum: type, value: Enum) !void {
            try self.emitName(@tagName(value));
        }

        /// A name that a type states, of an enum's value or of a variant without a payload, as an enum literal.
        pub fn emitName(self: *Self, name: []const u8) !void {
            try self.low.ident(name);
        }

        pub fn beginStructSized(self: *Self, comptime T: type, field_count: usize) !void {
            _ = T;
            try self.push(.{
                .object = try self.low.beginStruct(.{
                    .whitespace_style = .{ .fields = field_count },
                }),
            });
        }

        pub fn beginStruct(self: *Self, comptime T: type) !void {
            try self.beginStructSized(T, 0);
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

        pub fn beginStructField(self: *Self, comptime _: type, comptime name: []const u8, comptime FieldType: type) !bool {
            _ = FieldType;
            switch (self.current().*) {
                .object => |*container| try container.fieldPrefix(name),
                else => return error.InvalidZonState,
            }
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
            var container = self.pop();
            switch (container) {
                .object => |*object| try object.end(),
                else => return error.InvalidZonState,
            }
        }

        pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            try self.push(.{
                .array = try self.low.beginTuple(.{
                    .whitespace_style = .{ .fields = len },
                }),
            });
        }

        pub fn beginArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = Child;
            _ = index;
            switch (self.current().*) {
                .array => |*container| try container.fieldPrefix(),
                else => return error.InvalidZonState,
            }
        }

        pub fn endArrayItem(self: *Self, comptime Child: type, index: usize) !void {
            _ = self;
            _ = Child;
            _ = index;
        }

        pub fn endArray(self: *Self, comptime Child: type, len: usize) !void {
            _ = Child;
            _ = len;
            var container = self.pop();
            switch (container) {
                .array => |*array| try array.end(),
                else => return error.InvalidZonState,
            }
        }

        fn current(self: *Self) *Container {
            return &self.stack[self.stack_len - 1];
        }

        fn push(self: *Self, container: Container) !void {
            if (self.stack_len == self.stack.len) return error.ZonNestingTooDeep;
            self.stack[self.stack_len] = container;
            self.stack_len += 1;
        }

        fn pop(self: *Self) Container {
            self.stack_len -= 1;
            return self.stack[self.stack_len];
        }
    };
}

/// An `f80` or an `f128`, in decimal as `std.zon` writes a float, into a buffer that holds every one of its type.
fn writeWideFloat(low: *LowSerializer, value: anytype) !void {
    // Zero, infinity and NaN are short texts of their own.
    if (!std.math.isFinite(value) or value == 0) return low.float(value);
    var buffer: [std.fmt.float.bufferSize(.decimal, @TypeOf(value))]u8 = undefined;
    try low.writer.writeAll(std.fmt.float.render(&buffer, value, .{ .mode = .decimal }) catch unreachable);
}

/// A text as a string literal: `error.InvalidUtf8` when it is not UTF-8.
pub fn writeText(low: *LowSerializer, value: []const u8) !void {
    if (!bulk.validUtf8(value)) return error.InvalidUtf8;
    try writeLiteral(low.writer, value);
}

/// The string literal of `value`, with the bytes that `low.string` writes. It is spelled here because
/// `std.zig.stringEscape` gives the writer one byte at a time: a run that the literal holds as it is goes out in
/// one write, whether it is ASCII or not.
fn writeLiteral(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    var at: usize = 0;
    while (true) {
        const special = bulk.findLiteralSpecial(value, at);
        at = keptSequencesEnd(value, special);
        if (at != special) continue;
        if (at == value.len) break;
        if (at != start) try writer.writeAll(value[start..at]);
        // The ASCII escapes that follow one another, with no scan between them.
        while (true) {
            if (writer.buffer.len - writer.end >= 4) {
                writer.end += escapeByte(writer.buffer[writer.end..][0..4], value[at]);
            } else {
                var escape: [4]u8 = undefined;
                try writer.writeAll(escape[0..escapeByte(&escape, value[at])]);
            }
            at += 1;
            if (at == value.len or value[at] >= 0x80 or isPlain(value[at])) break;
        }
        start = at;
    }
    try writer.writeAll(value[start..]);
    try writer.writeByte('"');
}

/// Whether a literal holds the ASCII byte `byte` as it is.
fn isPlain(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f and byte != '"' and byte != '\\';
}

/// The end of the sequences of UTF-8 from `from` that are not ASCII and that a literal holds as they are: each valid one
/// but U+0085, U+2028, U+2029 and U+FEFF. What a literal does not hold is escaped byte by byte.
fn keptSequencesEnd(value: []const u8, from: usize) usize {
    var at = from;
    while (at < value.len and value[at] >= 0x80) {
        const len = std.unicode.utf8ByteSequenceLength(value[at]) catch break;
        if (len > value.len - at) break;
        switch (std.unicode.utf8Decode(value[at..][0..len]) catch break) {
            0x85, 0x2028, 0x2029, 0xfeff => break,
            else => at += len,
        }
    }
    return at;
}

/// The escape of `byte`, which a literal does not hold as it is, written to the start of `out`; how many bytes it is.
fn escapeByte(out: *[4]u8, byte: u8) usize {
    const hex = "0123456789abcdef";
    out.* = .{ '\\', 'x', hex[byte >> 4], hex[byte & 0xf] };
    out[1] = switch (byte) {
        '\n' => 'n',
        '\r' => 'r',
        '\t' => 't',
        '"', '\\' => byte,
        else => return 4,
    };
    return 2;
}

pub fn serialize(writer: *std.Io.Writer, value: anytype) !void {
    try serializeWith(writer, value, .{}, .{});
}

pub fn serializeWith(
    writer: *std.Io.Writer,
    value: anytype,
    comptime serde_cfg: anytype,
    comptime write_cfg: anytype,
) !void {
    const typed = @import("typed.zig");
    try typed.serialize(@This(), writer, value, serde_cfg, write_cfg);
}

fn effectiveWhitespace(cfg: anytype) bool {
    if (@hasField(@TypeOf(cfg), "whitespace")) return cfg.whitespace;
    return false;
}

test "ZON roundtrip keeps typed path working" {
    const root = @import("root.zig");
    const typed = @import("typed.zig");
    const Example = struct {
        name: []const u8,
        bounty: u32,
        role: enum { shipwright, sniper },

        pub const serde = .{
            .rename_all = .snake_case,
        };
    };

    const allocator = std.testing.allocator;
    const expected = Example{
        .name = "Franky",
        .bounty = 394_000_000,
        .role = .shipwright,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try root.serialize(root.zon, &out.writer, expected);
    const decoded = try parseSlice(Example, allocator, out.written());
    defer typed.free(allocator, decoded);

    try std.testing.expectEqualStrings(".{.name=\"Franky\",.bounty=394000000,.role=.shipwright}", out.written());
    try std.testing.expectEqualDeep(expected, decoded);
}

test "a ZON string literal has the bytes that std.zon writes, for every byte and for random text" {
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const check = struct {
        fn run(want: *std.Io.Writer.Allocating, got: *std.Io.Writer.Allocating, text: []const u8) !void {
            want.clearRetainingCapacity();
            got.clearRetainingCapacity();
            var low: LowSerializer = .{ .writer = &want.writer };
            try low.string(text, .{});
            try writeLiteral(&got.writer, text);
            try std.testing.expectEqualStrings(want.written(), got.written());
        }
    }.run;
    for (0..256) |byte| {
        const c: u8 = @intCast(byte);
        for ([_][]const u8{ &.{c}, &.{ 'a', c, 'b' }, &.{ c, c, 'a', 'b', c }, &.{ 0xe2, c, 'a' } }) |text| try check(&expected, &out, text);
    }
    // Whole and cut sequences, the code points that are escaped, and plain runs between them.
    const pieces = [_][]const u8{ "a", "plain text", "plain text that runs on past the widest vector of a scan, and on", " ", "\u{84}", "\u{86}", "\u{2027}", "\u{2029}", "\u{202a}", "\u{fefe}", "\u{65e5}", "\"", "\\", "\n", "\x7f", "\u{e9}", "\u{85}", "\u{2028}", "\u{feff}", "\u{1f600}", "\xe2", "\x80", "\xf4\x90\x80\x80", "\xc0\x80" };
    var prng = std.Random.DefaultPrng.init(0x20b);
    const random = prng.random();
    for (0..2000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        for (0..random.uintAtMost(usize, 12)) |_| try text.appendSlice(std.testing.allocator, pieces[random.uintLessThan(usize, pieces.len)]);
        try check(&expected, &out, text.items);
    }
}
