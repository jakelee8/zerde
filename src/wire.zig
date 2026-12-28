//! Fixed-layout wire types, generated from a schema type: the decoded form of a message laid out
//! the way C lays out a struct, so that code outside Zig (TypeScript over WebAssembly linear memory,
//! say) can read it by offsets with no walk and no parser.
//!
//! `Wire(T)` is the layout of schema type `T`, the same struct, enum, union and optional types the
//! typed layer reads and writes, with every serde rule (renames, integer keys, bounds, optional
//! policies, validators) applied by the typed layer as it always is: `decode` is the typed walk
//! (`typed.deserializeInto`) with `WireSink` assembling `Wire(T)` as it reads, with no `T` between,
//! so this module has no second set of rules.
//!
//!   - an integer and a float are themselves; a bool is a `u8` that must be 0 or 1; an enum is an integer; a `packed struct` is its
//!     backing integer, widened to 8, 16, 32 or 64 bits with its signedness kept;
//!   - text, a `ByteString`, a `Raw` and a slice are a `Span`: `extern struct { offset: u32, len: u32 }`,
//!     pointing at the bytes (`len` counts bytes), or at the contiguous `Wire(element)` array the
//!     decode wrote (`len` counts elements);
//!   - `?T` is `Opt(Wire(T))`: a presence byte, then the value (zero when absent);
//!   - a struct is an `extern struct` of its members, in declaration order;
//!   - a tagged union is `extern struct { tag: u8, payload: extern union { ... } }`: the tag is the
//!     variant's index in declaration order, and a variant without payload has no member in the union;
//!   - `[N]T` is `[N]Wire(T)`, and `[N]u8` is `[N]u8`.
//!
//! A span's offset is relative to a base address the caller names: 0 on wasm32, where an offset is
//! then a linear-memory address, or a real address on a native target. An offset or an end that does
//! not fit `u32` is `error.OffsetOutOfRange`; it is never truncated.
//!
//! Where the bytes are. A plain text or byte string is not copied: its span points into the input
//! (an aliased read), which must stay in place for as long as the wire value is read. A JSON string
//! with an escape, a chunked CBOR string, every array and the copy of a declared default are written
//! into the output buffer of the decode, so a span points into the input or the output, and both must
//! lie in memory that `base` reaches. The padding and unused union bytes of the items the spans name
//! are zero.
//!
//! `decode` takes two caller buffers, one for the output and one for what the reader keeps while it
//! reads, and no allocator. `sizes` computes at comptime how large they must be, and is a compile
//! error when a field a decode reaches has no bound. Each list is written once, at the size of its
//! elements' wire layout, as it is read: there is no typed value or typed array first.
//!
//! A wire value that came from outside is not trusted: `fromWire` and `encode` take a `Memory`,
//! the ranges a span may point into, and refuse a span outside them or misaligned for what it holds.
//!
//! `describe` gives the offset of every member, for a generator of accessors in another language.

const std = @import("std");
const Allocator = std.mem.Allocator;
const meta = @import("meta.zig");
const reflect = @import("reflect.zig");
const typed = @import("typed.zig");
const Instant = @import("timestamp.zig").Timestamp;
const root = @import("root.zig");
const cbor = @import("cbor.zig");
const json = @import("json.zig");
const bulk = @import("bulk.zig");
const sorted = @import("sorted.zig");
const resumable = @import("resumable.zig");
const sizing = @import("sizing.zig");
const growth = sizing.growth;

pub const Error = error{
    /// A span's offset or end does not fit `u32`, or lies before the base address.
    OffsetOutOfRange,
    /// A union tag or an enum value in a wire value names no variant or value.
    InvalidTag,
    /// The integer of a packed struct in a wire value is outside its backing integer, or its bits name a value the type does not define.
    InvalidValue,
    /// The input is longer than the config's `max_input_bytes`, which `sizes` relies on.
    InputTooLarge,
    /// A time's seconds do not fit `i64`.
    TimestampOutOfRange,
    /// A wire time has a second or more of nanoseconds.
    InvalidTimestamp,
    /// A text of a wire value has not the length of the `*const [N:0]u8` it is rebuilt as.
    LengthMismatch,
};

/// A byte range, relative to a base address.
pub const Span = extern struct {
    offset: u32,
    len: u32,
};

/// An optional value: a presence byte (0 or 1), then the value, zeroed when absent.
pub fn Opt(comptime V: type) type {
    return extern struct {
        present: u8,
        value: V align(memberAlign(V)),
    };
}

/// The layout of a `zerde.Timestamp`: seconds since 1970 and the nanoseconds after them.
pub const Timestamp = extern struct {
    seconds: i64 align(8),
    nanoseconds: u32,
};

/// The alignment of a member of the wire type `W`: 8 for a 64-bit integer or float and for an array of them, which some targets
/// align to 4, so that a layout is the same on every target.
fn memberAlign(comptime W: type) usize {
    return switch (@typeInfo(W)) {
        .int, .float => if (@bitSizeOf(W) == 64) 8 else @alignOf(W),
        .array => |info| memberAlign(info.child),
        else => @alignOf(W),
    };
}

/// The fixed-layout type of schema type `T`.
pub fn Wire(comptime T: type) type {
    @setEvalBranchQuota(1_000_000);
    return switch (comptime reflect.kindOf(T)) {
        .bool => u8,
        .int => blk: {
            // A layout that is the same on every target has no usize, no C type, and no width that
            // an extern struct refuses.
            const bits = @typeInfo(T).int.bits;
            if (meta.isTargetSized(T) or (bits != 8 and bits != 16 and bits != 32 and bits != 64)) {
                @compileError("a wire integer is u8, u16, u32, u64 or the signed kind, never usize or a C type: " ++ @typeName(T));
            }
            break :blk T;
        },
        .float => blk: {
            if (@typeInfo(T).float.bits != 32 and @typeInfo(T).float.bits != 64) @compileError("a wire float is f32 or f64: " ++ @typeName(T));
            break :blk T;
        },
        .text, .byte_string, .raw => Span,
        .timestamp => Timestamp,
        .uuid => [16]u8,
        // A span of items without size would name no memory: how many there were is lost, and nothing says so.
        .list => if (isSizeless(@typeInfo(T).pointer.child))
            @compileError("a wire list item of size 0 has no wire layout: " ++ @typeName(@typeInfo(T).pointer.child))
        else
            Span,
        .byte_array => T,
        .array => [@typeInfo(T).array.len]Wire(@typeInfo(T).array.child),
        .optional => blk: {
            if (@typeInfo(@typeInfo(T).optional.child) == .optional) @compileError("a nested optional has no wire form: " ++ @typeName(T));
            break :blk Opt(Wire(@typeInfo(T).optional.child));
        },
        .pointer => @compileError("a pointer has no wire layout (it would be by value, and a recursive type has no size): use a slice, or an optional: " ++ @typeName(T)),
        .@"enum" => EnumInt(T),
        .@"packed" => PackedWire(T),
        .@"struct", .sorted_map => StructWire(T),
        .@"union" => UnionWire(T),
        // A wire read takes CBOR or JSON, which have none of another format's items.
        .hook, .none, .native => @compileError(@typeName(T) ++ " has no wire layout"),
    };
}

/// Whether `Wire(T)` has size 0: an array of no items or of items without size, and a struct of nothing else. It is told from
/// `T`, since a type that recurses through a list cannot ask for its own layout.
fn isSizeless(comptime T: type) bool {
    return switch (comptime reflect.kindOf(T)) {
        .byte_array, .array => @typeInfo(T).array.len == 0 or isSizeless(@typeInfo(T).array.child),
        .@"struct" => blk: {
            for (@typeInfo(T).@"struct".field_types) |FieldType| {
                if (!isSizeless(FieldType)) break :blk false;
            }
            break :blk true;
        },
        // A sorted map holds the span of its entries.
        .bool, .int, .float, .text, .byte_string, .raw, .native, .timestamp, .uuid, .optional, .list, .pointer, .@"enum", .sorted_map, .@"packed", .@"union", .hook, .none => false,
    };
}

/// The integer an enum is on the wire: the smallest of 8, 16, 32 and 64 bits, signed when a value is negative, that holds every value. (An
/// enum's own tag type can be `u2`, which an extern struct refuses.) Every number of the tag type is a value of a non-exhaustive enum, so no value
/// that a read gives lacks a place. A tag type whose width depends on the target counts as 64 bits, which keeps the layout the same everywhere.
fn EnumInt(comptime T: type) type {
    comptime {
        const info = @typeInfo(T).@"enum";
        var low: i128 = 0;
        var high: i128 = 0;
        if (info.mode == .nonexhaustive) {
            const tag = @typeInfo(info.tag_type).int;
            const bits = if (meta.isTargetSized(info.tag_type)) 64 else tag.bits;
            if (bits > 64) @compileError("a non-exhaustive enum on the wire needs a tag type of at most 64 bits: " ++ @typeName(T));
            low = std.math.minInt(@Int(tag.signedness, bits));
            high = std.math.maxInt(@Int(tag.signedness, bits));
        } else for (info.field_values) |value| {
            low = @min(low, value);
            high = @max(high, value);
        }
        const signed = low < 0;
        for ([_]u16{ 8, 16, 32, 64 }) |bits| {
            const Candidate = @Int(if (signed) .signed else .unsigned, bits);
            if (low >= std.math.minInt(Candidate) and high <= std.math.maxInt(Candidate)) return Candidate;
        }
        @compileError("an enum value does not fit 64 bits: " ++ @typeName(T));
    }
}

/// The integer a packed struct is on the wire: its backing integer widened, keeping its signedness, to the smallest of 8, 16, 32
/// and 64 bits that holds it (as `EnumInt` does for an enum), since an extern struct refuses `u3`.
fn PackedWire(comptime T: type) type {
    comptime {
        meta.checkPacked(T);
        const backing = @typeInfo(meta.PackedInt(T)).int;
        for ([_]u16{ 8, 16, 32, 64 }) |bits| {
            if (backing.bits <= bits) return @Int(backing.signedness, bits);
        }
        @compileError("a packed struct on the wire has a backing integer of at most 64 bits: " ++ @typeName(T));
    }
}

fn StructWire(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple) @compileError("a tuple has no wire layout: " ++ @typeName(T));
    comptime var names: [info.field_names.len][]const u8 = undefined;
    comptime var types: [info.field_names.len]type = undefined;
    comptime var attrs: [info.field_names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    inline for (info.field_names, info.field_types, 0..) |name, FieldType, index| {
        names[index] = name;
        types[index] = Wire(FieldType);
        attrs[index] = .{ .@"align" = memberAlign(types[index]) };
    }
    return @Struct(.@"extern", null, &names, &types, &attrs);
}

fn UnionWire(comptime T: type) type {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) @compileError("a union needs a tag to have a wire layout: " ++ @typeName(T));
    if (info.field_names.len > 256) @compileError("a wire union has at most 256 variants: " ++ @typeName(T));
    comptime var names: [info.field_names.len][]const u8 = undefined;
    comptime var types: [info.field_names.len]type = undefined;
    comptime var attrs: [info.field_names.len]std.builtin.Type.Union.FieldAttributes = undefined;
    comptime var count = 0;
    inline for (info.field_names, info.field_types) |name, PayloadType| {
        if (PayloadType == void) continue;
        names[count] = name;
        types[count] = Wire(PayloadType);
        attrs[count] = .{ .@"align" = memberAlign(types[count]) };
        count += 1;
    }
    const Payload = if (count == 0)
        extern union { unused: u8 }
    else
        @Union(.@"extern", null, names[0..count], types[0..count], attrs[0..count]);
    return extern struct {
        tag: u8,
        payload: Payload,
    };
}

/// The index of the variant named `name` in `T`, which is its tag on the wire.
fn variantIndex(comptime T: type, comptime name: []const u8) u8 {
    inline for (@typeInfo(T).@"union".field_names, 0..) |variant, index| {
        if (comptime std.mem.eql(u8, variant, name)) return index;
    }
    unreachable;
}

/// The ranges of memory a span may point into, and what its offsets are relative to.
pub const Memory = struct {
    base: usize,
    /// Typically the input and the output of a decode. A span outside all of them is refused.
    regions: []const []const u8,

    /// The `len` items of `size` bytes and `alignment` that `span` names, or `error.OffsetOutOfRange`
    /// when any of it lies outside the regions, the address is misaligned, or a sum overflows.
    pub inline fn resolve(self: Memory, span: Span, comptime size: usize, comptime alignment: usize) Error![]const u8 {
        if (span.len == 0) return &.{};
        const start = std.math.add(usize, self.base, span.offset) catch return error.OffsetOutOfRange;
        const length = std.math.mul(usize, span.len, size) catch return error.OffsetOutOfRange;
        const end = std.math.add(usize, start, length) catch return error.OffsetOutOfRange;
        if (start & (alignment - 1) != 0) return error.OffsetOutOfRange;
        for (self.regions) |region| {
            const low = @intFromPtr(region.ptr);
            if (start >= low and end <= low + region.len) {
                const pointer: [*]const u8 = @ptrFromInt(start);
                return pointer[0..length];
            }
        }
        return error.OffsetOutOfRange;
    }

    /// The span of `bytes`, which a region must hold: the inverse of `resolve`. Bytes outside the regions, and an offset or an
    /// end that does not fit `u32` or lies before `base`, are `error.OffsetOutOfRange`. No bytes are the empty span.
    pub inline fn spanOf(self: Memory, bytes: []const u8) Error!Span {
        const span = try self.offsetSpan(bytes);
        if (bytes.len == 0) return span;
        const start = @intFromPtr(bytes.ptr);
        for (self.regions) |region| {
            const low = @intFromPtr(region.ptr);
            if (start >= low and start + bytes.len <= low + region.len) return span;
        }
        return error.OffsetOutOfRange;
    }

    /// `spanOf` without the search for a region, for bytes that lie in one by construction: what a read took from the input or
    /// wrote into its output (`WireSink`).
    fn offsetSpan(self: Memory, bytes: []const u8) Error!Span {
        if (bytes.len == 0) return .{ .offset = 0, .len = 0 };
        const start = @intFromPtr(bytes.ptr);
        if (start < self.base) return error.OffsetOutOfRange;
        const offset = start - self.base;
        const end = std.math.add(usize, offset, bytes.len) catch return error.OffsetOutOfRange;
        if (end > std.math.maxInt(u32)) return error.OffsetOutOfRange;
        return .{ .offset = @intCast(offset), .len = @intCast(bytes.len) };
    }

    /// The span of the wire items of a list: it counts items, not bytes.
    pub inline fn listSpanOf(self: Memory, items: anytype) Error!Span {
        const bytes = try self.spanOf(std.mem.sliceAsBytes(items));
        return .{ .offset = bytes.offset, .len = @intCast(items.len) };
    }

    /// The bytes a span of bytes names.
    pub fn bytesOf(self: Memory, span: Span) Error![]const u8 {
        return self.resolve(span, 1, 1);
    }

    /// The elements a span of a list names.
    pub fn listOf(self: Memory, comptime Elem: type, span: Span) Error![]const Elem {
        const bytes = try self.resolve(span, @sizeOf(Elem), @alignOf(Elem));
        if (bytes.len == 0) return &.{};
        const pointer: [*]const Elem = @ptrCast(@alignCast(bytes.ptr));
        return pointer[0..span.len];
    }
};

/// Whether a list of `Elem` is its own wire layout: integers, floats and byte arrays. (Not bools: a
/// bool is a byte that must be 0 or 1, which a wire value from outside has to be checked for.)
fn isScalarList(comptime Elem: type) bool {
    const kind = reflect.kindOf(Elem);
    return kind == .int or kind == .float or kind == .byte_array;
}

/// Writes `value` into its wire layout in `dest`, whose padding and unused union bytes are zeroed, and points every span of it
/// into `memory`. Text, byte strings, `Raw` items and lists of scalars that lie in a region are named where they are; any other
/// is copied into `allocator`, and every array of structs, unions, optionals, enums, bools or arrays is allocated there, so the
/// allocator must give memory that a region holds (`error.OffsetOutOfRange` otherwise). Nothing is freed, on an error either:
/// use an arena or a fixed buffer. After an error `dest` is not to be used.
///
/// It refuses what the other writes refuse, so a program that reads the layout can rely on the same facts whether `decode` or
/// `toWire` made it: text that is not UTF-8 (`error.InvalidUtf8`), a `Raw` that is not one item (the errors of a write of it), a
/// `SortedMap` out of order (`error.DuplicateField`, `error.NonDeterministicEncoding`), a `Timestamp` out of range
/// (`error.TimestampOutOfRange`), extras that a write of their format refuses and more than 128 open containers (`error.WireNestingTooDeep`, or the format's nesting error
/// for a `Raw` that nests too deeply with those around it). Bounds and a `check` are not applied, as in the other writes.
///
/// `sizes(.resumable, T, serde_cfg, cbor_cfg).output` bytes of `allocator` are enough for a value whose strict CBOR frame a
/// resumable read with that config accepts: that read allocates the same lists, and copies at least the same texts, byte strings
/// and `Raw` items. The bounds of the type alone are not enough, because the size also rests on each limit of the config:
/// `max_depth`, `max_items`, `max_string_len` and `max_input_bytes`.
pub fn toWire(comptime T: type, allocator: Allocator, memory: Memory, value: T, dest: *Wire(T)) !void {
    var counts: Counts = .{};
    try place(T, &counts, allocator, memory, value, dest);
}

/// The span of the `items` where they lie, when a region of `memory` holds them, and of a copy in `allocator` otherwise.
inline fn placedSpan(comptime E: type, allocator: Allocator, memory: Memory, items: []const E) !Span {
    return memory.listSpanOf(items) catch try memory.listSpanOf(try allocator.dupe(E, items));
}

fn place(comptime T: type, counts: *Counts, allocator: Allocator, memory: Memory, value: T, dest: *Wire(T)) anyerror!void {
    @setEvalBranchQuota(1_000_000);
    @memset(std.mem.asBytes(dest), 0);
    switch (comptime reflect.kindOf(T)) {
        .bool => dest.* = @intFromBool(value),
        .int, .float, .byte_array => dest.* = value,
        .timestamp => try putTime(dest, value),
        .uuid => dest.* = value.bytes,
        .text => {
            if (!bulk.validUtf8(value)) return error.InvalidUtf8;
            dest.* = try placedSpan(u8, allocator, memory, value);
        },
        .byte_string => dest.* = try placedSpan(u8, allocator, memory, value.bytes),
        .raw => {
            switch (T.zerde_raw_format) {
                .cbor => try cbor.verifyItem(value.bytes, false, false, counts.depth),
                .json => try json.verifyText(value.bytes, counts.depth),
            }
            dest.* = try placedSpan(u8, allocator, memory, value.bytes);
        },
        .list => {
            try enter(null, counts);
            defer leave(counts);
            const Elem = @typeInfo(T).pointer.child;
            // The typed array of a scalar already has the wire layout.
            if (comptime isScalarList(Elem)) {
                dest.* = try placedSpan(Elem, allocator, memory, value);
                return;
            }
            const items = try allocator.alloc(Wire(Elem), value.len);
            for (value, items) |item, *slot| try place(Elem, counts, allocator, memory, item, slot);
            dest.* = try memory.listSpanOf(items);
        },
        .array => {
            try enter(null, counts);
            defer leave(counts);
            for (value, dest) |item, *slot| try place(@typeInfo(T).array.child, counts, allocator, memory, item, slot);
        },
        .optional => if (value) |present| {
            dest.present = 1;
            try place(@typeInfo(T).optional.child, counts, allocator, memory, present, &dest.value);
        },
        .@"enum" => dest.* = @intCast(@backingInt(value)),
        .@"packed" => dest.* = @intCast(meta.packedToInt(T, value)),
        .@"struct" => {
            try enter(null, counts);
            defer leave(counts);
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FieldType| {
                if (comptime meta.isExtrasField(T, name)) {
                    try placeExtras(T, FieldType, counts.depth - 1, allocator, memory, @field(value, name), &@field(dest, name));
                } else {
                    try place(FieldType, counts, allocator, memory, @field(value, name), &@field(dest, name));
                }
            }
        },
        // A sorted map is one container, and its entries are not containers of their own.
        .sorted_map => {
            try enter(null, counts);
            defer leave(counts);
            const entries = value.entries;
            const items = try allocator.alloc(Wire(T.Entry), entries.len);
            for (entries, items, 0..) |entry, *slot, index| {
                if (index > 0) try sorted.checkNext(entries[index - 1].key, entry.key);
                @memset(std.mem.asBytes(slot), 0);
                try place([]const u8, counts, allocator, memory, entry.key, &slot.key);
                try place(T.Value, counts, allocator, memory, entry.value, &slot.value);
            }
            dest.entries = try memory.listSpanOf(items);
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                dest.tag = variantIndex(T, @tagName(tag));
                if (@TypeOf(payload) != void) {
                    // An untagged union is not a container: it opens no level (`reflect.levels`).
                    const counted = comptime reflect.levels(T) == 1;
                    if (counted) try enter(null, counts);
                    defer if (counted) leave(counts);
                    try place(@TypeOf(payload), counts, allocator, memory, payload, &@field(dest.payload, @tagName(tag)));
                }
            },
        },
        .hook, .none, .pointer, .native => unreachable,
    }
}

/// Places the extras of struct `T`, a `Raw` or an optional one, inside `depth` containers around the struct, checked as the write of
/// their format checks them. An extras field without bytes holds no item, and `dest`, which is zeroed, stays so.
fn placeExtras(comptime T: type, comptime Field: type, depth: usize, allocator: Allocator, memory: Memory, value: Field, dest: *Wire(Field)) !void {
    const bytes = typed.extrasBytes(value);
    if (bytes.len == 0) return;
    const optional = @typeInfo(Field) == .optional;
    const Item = if (optional) @typeInfo(Field).optional.child else Field;
    const declared = comptime typed.declaredKeys(T, @typeInfo(T).@"struct", .{});
    switch (Item.zerde_raw_format) {
        .cbor => try cbor.verifyExtras(bytes, depth, declared),
        .json => try json.verifyExtras(bytes, depth, declared),
    }
    const span = try placedSpan(u8, allocator, memory, bytes);
    if (optional) {
        dest.present = 1;
        dest.value = span;
    } else dest.* = span;
}

/// Writes a time into its layout field by field: the layout has padding, which an assignment of the whole struct would fill
/// with whatever a temporary holds.
fn putTime(dest: *Timestamp, value: Instant) Error!void {
    const parts = try value.split();
    dest.seconds = parts.seconds;
    dest.nanoseconds = parts.nanoseconds;
}

/// The limits a rebuild holds to for `encode`: the ones a read of the same type under `read_cfg` applies to what it builds, so the arena
/// has a bound (`encodeArenaSize`) whatever the wire value is. It refuses a list longer than the `max_len` of its field or element
/// (`error.LengthOutOfBounds`), more than `max_items` rebuilt elements in all (`error.TooManyItems`, which bounds spans that alias),
/// and containers nested deeper than `max_depth` (the format's own error, `error.CborNestingTooDeep` or `error.JsonNestingTooDeep`, which
/// bounds the recursion of a span that names its own container). It does not apply `min_len`, `min`, `max`, a struct's `check` or a
/// `Raw` validator, so the output is not made readable under `read_cfg`.
pub fn Limited(comptime Format: type, comptime serde_cfg: anytype, comptime read_cfg: anytype) type {
    const held = limitsOf(Format, read_cfg);
    return struct {
        pub const format = Format;
        pub const serde = serde_cfg;
        pub const limits = held;
    };
}

/// The most containers a read or a rebuild holds open.
const max_open_containers = meta.max_nesting;

/// What a rebuild has counted so far.
const Counts = struct { depth: usize = 0, items: u64 = 0 };

/// Opens a container of the wire form: one level more than the limit is refused.
fn enter(comptime limited: ?type, counts: *Counts) !void {
    counts.depth += 1;
    const L = limited orelse {
        // A span may name its own container, so a rebuild with no read's limits still bounds its recursion.
        if (counts.depth > max_open_containers) return error.WireNestingTooDeep;
        return;
    };
    if (counts.depth > L.limits.max_depth) return if (comptime L.format == cbor) error.CborNestingTooDeep else error.JsonNestingTooDeep;
}

fn leave(counts: *Counts) void {
    counts.depth -= 1;
}

/// The typed value of a wire value, the inverse of `toWire`. Arrays are allocated in `allocator`;
/// text, byte strings, raw items and the elements of a scalar list point at the memory the spans
/// name. Every span is checked against `memory` (`error.OffsetOutOfRange`), and an enum value, a
/// union tag or a presence byte that means nothing is `error.InvalidTag`. `limited` is null, or
/// `Limited(Format, serde_cfg, read_cfg)` to hold the rebuild to a read's limits, as `encode` does.
/// With null, more than 128 open containers are `error.WireNestingTooDeep`; spans may alias, so only `allocator` bounds how
/// much the rebuild of a wire value from outside takes.
pub fn fromWire(comptime T: type, comptime limited: ?type, allocator: Allocator, memory: Memory, wire: Wire(T)) (Allocator.Error || Error || LimitError)!T {
    var counts: Counts = .{};
    return rebuild(T, limited, .{}, &counts, allocator, memory, wire);
}

/// The errors of a rebuild that holds to limits.
pub const LimitError = error{ LengthOutOfBounds, TooManyItems, CborNestingTooDeep, JsonNestingTooDeep, WireNestingTooDeep };

/// The list of `Elem` that `wire` names, rebuilt in `allocator` unless it is scalar; `bounds` and `counts` are `fromWire`'s.
fn rebuildList(comptime Elem: type, comptime limited: ?type, comptime bounds: meta.Bounds, counts: *Counts, allocator: Allocator, memory: Memory, wire: Span) (Allocator.Error || Error || LimitError)![]const Elem {
    const source = try memory.listOf(Wire(Elem), wire);
    try countItems(limited, bounds, comptime !isScalarList(Elem), counts, source.len);
    if (comptime isScalarList(Elem)) return source;
    const items = try allocator.alloc(Elem, source.len);
    const elem_bounds = comptime meta.elemBounds(bounds);
    for (source, items) |item, *slot| slot.* = try rebuild(Elem, limited, elem_bounds, counts, allocator, memory, item);
    return items;
}

/// Holds a list or a sorted map of `len` entries to the read's limits; with `rebuilt` its items take memory and count.
inline fn countItems(comptime limited: ?type, comptime bounds: meta.Bounds, comptime rebuilt: bool, counts: *Counts, len: usize) LimitError!void {
    const L = limited orelse return;
    if (len > bounds.max_len) return error.LengthOutOfBounds;
    if (comptime !rebuilt) return;
    counts.items += len;
    if (L.limits.max_items) |budget| if (counts.items > budget) return error.TooManyItems;
}

fn rebuild(comptime T: type, comptime limited: ?type, comptime bounds: meta.Bounds, counts: *Counts, allocator: Allocator, memory: Memory, wire: Wire(T)) (Allocator.Error || Error || LimitError)!T {
    @setEvalBranchQuota(1_000_000);
    return switch (comptime reflect.kindOf(T)) {
        .bool => switch (wire) {
            0 => false,
            1 => true,
            else => error.InvalidTag,
        },
        .int, .float, .byte_array => wire,
        .timestamp => try Instant.join(wire.seconds, wire.nanoseconds),
        .uuid => .{ .bytes = wire },
        .text => if (comptime @typeInfo(T).pointer.size == .one) blk: {
            const bytes = try memory.bytesOf(wire);
            if (bytes.len != @typeInfo(@typeInfo(T).pointer.child).array.len) return error.LengthMismatch;
            break :blk try (typed.TypedSink{}).literal(T, allocator, bytes, true);
        } else try memory.bytesOf(wire),
        .byte_string, .raw => .{ .bytes = try memory.bytesOf(wire) },
        .list => blk: {
            try enter(limited, counts);
            defer leave(counts);
            break :blk try rebuildList(@typeInfo(T).pointer.child, limited, bounds, counts, allocator, memory, wire);
        },
        .array => blk: {
            try enter(limited, counts);
            defer leave(counts);
            var out: T = undefined;
            typed.setSentinel(T, &out);
            for (wire, &out) |item, *slot| slot.* = try rebuild(@typeInfo(T).array.child, limited, .{}, counts, allocator, memory, item);
            break :blk out;
        },
        .optional => blk: {
            const Child = @typeInfo(T).optional.child;
            break :blk switch (wire.present) {
                0 => null,
                1 => try rebuild(Child, limited, bounds, counts, allocator, memory, wire.value),
                else => error.InvalidTag,
            };
        },
        .@"enum" => blk: {
            const tag = std.math.cast(@typeInfo(T).@"enum".tag_type, wire) orelse break :blk error.InvalidTag;
            break :blk std.enums.fromInt(T, tag) orelse error.InvalidTag;
        },
        // The wire integer is the backing integer's own value, widened: a value outside its range is no bit pattern of the type.
        .@"packed" => blk: {
            const bits = std.math.cast(meta.PackedInt(T), wire) orelse break :blk error.InvalidValue;
            break :blk try meta.packedFromInt(T, bits);
        },
        .@"struct" => blk: {
            try enter(limited, counts);
            defer leave(counts);
            var out: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FieldType| {
                const field_bounds: meta.Bounds = comptime if (limited) |L| meta.effectiveBounds(T, name, L.serde) else .{};
                @field(out, name) = try rebuild(FieldType, limited, field_bounds, counts, allocator, memory, @field(wire, name));
            }
            break :blk out;
        },
        // A sorted map is one container, and its entries are not containers of their own.
        .sorted_map => blk: {
            try enter(limited, counts);
            defer leave(counts);
            const source = try memory.listOf(Wire(T.Entry), wire.entries);
            try countItems(limited, bounds, true, counts, source.len);
            const entries = try allocator.alloc(T.Entry, source.len);
            for (source, entries) |item, *entry| {
                inline for (comptime reflect.children(T, bounds, if (limited) |L| L.serde else .{})) |child| {
                    @field(entry, child.name) = try rebuild(child.type, limited, child.bounds, counts, allocator, memory, @field(item, child.name));
                }
            }
            break :blk .{ .entries = entries };
        },
        .@"union" => blk: {
            inline for (@typeInfo(T).@"union".field_names, @typeInfo(T).@"union".field_types, 0..) |name, PayloadType, index| {
                if (wire.tag == index) {
                    if (PayloadType == void) break :blk @unionInit(T, name, {});
                    // An untagged union is not a container: it opens no level (`reflect.levels`).
                    const counted = comptime reflect.levels(T) == 1;
                    if (counted) try enter(limited, counts);
                    defer if (counted) leave(counts);
                    const payload_bounds: meta.Bounds = comptime if (limited) |L| meta.effectiveBounds(T, name, L.serde) else .{};
                    break :blk @unionInit(T, name, try rebuild(PayloadType, limited, payload_bounds, counts, allocator, memory, @field(wire.payload, name)));
                }
            }
            break :blk error.InvalidTag;
        },
        .hook, .none, .pointer, .native => unreachable,
    };
}

/// The result of `decode`: the wire value and the bytes of `output` that hold what it points at.
pub fn Decoded(comptime T: type) type {
    return struct { value: Wire(T), used: usize };
}

/// Reads one `T` from `input` in `Format` (`zerde.cbor` or `zerde.json`) into its wire layout, with no allocator. The read is
/// aliased and applies every rule of `T` and of `format_cfg` (strict mode, limits, bounds, validators, keys, optional policies)
/// as a typed read does.
///
/// `output` takes what the wire value points at outside the input (the arrays, the rewritten strings and the copies of declared
/// defaults), and stays. `scratch` takes what the reader keeps while it reads (the key records of a `Raw`: lenient CBOR's, and
/// JSON's for the repeated-key check and the strings it decodes) and the block that a `Raw` field's validator runs on
/// (`Bounds.validate_bytes`, which a validator must state here). It is free for reuse as soon as the call returns, and may be
/// empty for a strict CBOR read and for a JSON read without a `Raw`, if there is no validator. `sizes(.{ .whole = Format }, T,
/// serde_cfg, format_cfg)` gives a size of each that is enough for any input the config allows. A caller with one buffer cuts it
/// at `output`. A buffer too small is `error.OutOfMemory`.
///
/// `base` is the address spans are relative to, and the input and `output` must be memory it reaches. The wire value points into
/// `input` and `output`, which must stay where they are.
///
/// A field that the input does not name takes a copy of its declared default, so a default that the read can place is one that a
/// write takes (`toWire`): anything else, an empty `Raw` or a text that is not UTF-8 among them, is a compile error.
pub fn decode(
    comptime Format: type,
    comptime T: type,
    output: []u8,
    scratch: []u8,
    base: usize,
    input: []const u8,
    comptime serde_cfg: anytype,
    comptime format_cfg: anytype,
) !Decoded(T) {
    if (comptime meta.namesLimit(@TypeOf(format_cfg), "max_input_bytes")) {
        if (input.len > format_cfg.limits.max_input_bytes) return error.InputTooLarge;
    }
    comptime assertDefaults(T, serde_cfg, limitsOf(Format, format_cfg));
    var arena = std.heap.FixedBufferAllocator.init(output);
    var work = std.heap.FixedBufferAllocator.init(scratch);
    const regions = [2][]const u8{ input, output };
    const sink: WireSink = .{ .memory = .{ .base = base, .regions = &regions }, .arena = &arena };
    var deserializer = try Format.sliceDeserializer(work.allocator(), input, format_cfg);
    defer deserializer.deinit(work.allocator());
    deserializer.can_borrow_strings = true;
    const value = try typed.deserializeInto(sink, T, arena.allocator(), &deserializer, serde_cfg);
    try deserializer.finish();
    return .{ .value = value, .used = arena.end_index };
}

/// Builds the fixed layout as the typed walk reads, for `typed.deserializeInto`: what `typed.TypedSink`
/// does for the Zig value. Arrays are written into the arena, over the output buffer, at their exact size, and a span names them.
/// What the sink names lies in a region of `memory` by construction (the input it borrows from and the arena it writes), so a
/// span is not searched for one.
pub const WireSink = struct {
    memory: Memory,
    arena: *std.heap.FixedBufferAllocator,

    /// The typed walk reads into regions that a size function reserves: a validator of a `Raw` states its bound (`Bounds.validate_bytes`).
    pub const fixed_regions = true;

    pub fn Of(comptime T: type) type {
        return Wire(T);
    }

    pub fn scalar(_: WireSink, comptime T: type, value: T) !Wire(T) {
        return switch (comptime reflect.kindOf(T)) {
            .bool => @intFromBool(value),
            .@"packed" => @intCast(meta.packedToInt(T, value)),
            .int, .float, .byte_array => value,
            .uuid => value.bytes,
            .text, .byte_string, .raw, .native, .timestamp, .optional, .array, .list, .pointer, .@"enum", .@"struct", .sorted_map, .@"union", .hook, .none => comptime unreachable,
        };
    }

    /// `dest` is zeroed already (`fresh`, `someDest`, `unionDest`).
    pub fn timestamp(_: WireSink, dest: *Timestamp, value: Instant) !void {
        try putTime(dest, value);
    }

    pub fn text(self: WireSink, comptime _: type, bytes: []const u8) !Span {
        return self.memory.offsetSpan(bytes);
    }

    /// The text a `text` result names. The key of a sorted entry was just placed in a region `memory` covers (a sorted
    /// entry's key is never left in the stream, `typedOwned`), so it resolves.
    pub fn textOf(self: WireSink, text_value: Span) []const u8 {
        return self.memory.bytesOf(text_value) catch unreachable;
    }

    /// A literal's type is a span of its text, as a slice is.
    pub fn literal(_: WireSink, comptime _: type, _: Allocator, text_value: Span, _: bool) !Span {
        return text_value;
    }

    pub fn bytesOf(self: WireSink, comptime _: type, bytes: []const u8) !Span {
        return self.memory.offsetSpan(bytes);
    }

    /// A text or a byte string left in the stream (`StreamResumable`): its span is where it is in the stream, not in memory.
    pub fn span(_: WireSink, comptime _: type, start: u64, len: usize) !Span {
        if (len == 0) return .{ .offset = 0, .len = 0 };
        const end = std.math.add(u64, start, len) catch return error.OffsetOutOfRange;
        if (end > std.math.maxInt(u32)) return error.OffsetOutOfRange;
        return .{ .offset = @intCast(start), .len = @intCast(len) };
    }

    /// The span of a list counts elements, not bytes.
    pub fn list(self: WireSink, comptime T: type, items: []Wire(@typeInfo(T).pointer.child)) !Span {
        const bytes = try self.memory.offsetSpan(std.mem.sliceAsBytes(items));
        return .{ .offset = bytes.offset, .len = @intCast(items.len) };
    }

    /// Makes `dest` the present optional and gives its value to read into; with `init` false it is present already.
    pub fn someDest(_: WireSink, comptime T: type, dest: *Wire(T), init: bool) *Wire(@typeInfo(T).optional.child) {
        if (init) {
            @memset(std.mem.asBytes(dest), 0);
            dest.present = 1;
        }
        return &dest.value;
    }

    pub fn none(_: WireSink, comptime T: type, dest: *Wire(T)) !void {
        @memset(std.mem.asBytes(dest), 0);
    }

    pub fn enumOf(_: WireSink, comptime T: type, value: T) !Wire(T) {
        return @intCast(@backingInt(value));
    }

    /// Makes `dest` the variant `name` and gives its payload to read into; with `init` false it is that variant already.
    pub fn unionDest(_: WireSink, comptime T: type, comptime name: []const u8, dest: *Wire(T), init: bool) *@FieldType(@FieldType(Wire(T), "payload"), name) {
        if (init) {
            @memset(std.mem.asBytes(dest), 0);
            dest.tag = variantIndex(T, name);
        }
        return &@field(dest.payload, name);
    }

    pub fn unionVoid(_: WireSink, comptime T: type, comptime name: []const u8, dest: *Wire(T)) !void {
        @memset(std.mem.asBytes(dest), 0);
        dest.tag = variantIndex(T, name);
    }

    /// The default is in static memory, which no region of a wire read holds: what a span would point at is copied into the output.
    /// The checks of `toWire` cannot fail on it, since a default that no write takes does not compile (`assertDefaults`).
    pub fn fromDefault(self: WireSink, comptime T: type, allocator: Allocator, value: T, dest: *Wire(T)) !void {
        try toWire(T, allocator, self.memory, value, dest);
    }

    /// Code that reads the wire bytes sees every one of them, so no padding keeps what the output held before.
    pub fn fresh(items: anytype) void {
        @memset(std.mem.sliceAsBytes(items), 0);
    }

    /// A struct's `check` takes the typed struct, so it is rebuilt from the wire struct for the call, in
    /// arena space that is handed back at once. A type without a `check` costs nothing.
    pub fn check(self: WireSink, comptime T: type, allocator: Allocator, result: *const Wire(T)) anyerror!void {
        if (comptime !@hasDecl(T, "check")) return;
        const mark = self.arena.end_index;
        defer self.arena.end_index = mark;
        const view = try fromWire(T, null, allocator, self.memory, result.*);
        try view.check();
    }

    /// Nothing is released: the output of a decode that fails is the caller's to use again.
    pub fn free(_: WireSink, comptime _: type, _: Allocator, _: anytype, _: bool) void {}
};

/// Writes a wire value in `Format`, as the typed value it came from would be written: the same
/// field order, keys, optional policy and determinism. The typed value is rebuilt in `arena`
/// first (the arrays of structs, unions, optionals, enums and arrays; text and scalar lists point at
/// the memory the spans name), because the writers stream and keep no memory of their own. Every
/// span is checked against `memory`; `arena` is put back as it was when the write is done.
///
/// A wire value that the caller built is bound by no limit, so the rebuild holds to the limits of `read_cfg`, the read config that a
/// decode of the same type uses (`Limited`): a list longer than its `max_len`, more than `max_items` rebuilt elements (spans may
/// alias, so one array can be rebuilt many times) and nesting past `max_depth` (a span may name its own container) are refused.
/// `encodeArenaSize` is then the size of `arena` that is enough for any wire value `encode` accepts, and every list must have a bound
/// for it (a compile error where one has none). These limits bound the arena; they do not make the output readable under `read_cfg`:
/// `min_len`, `min`, `max`, a struct's `check` and a `Raw` validator are not applied, and `format_cfg` may differ from what a read expects.
/// A read does not hold a declared default to these limits and `encode` does, so a decoded value with a default longer than its
/// `max_len`, or with defaults that pass `max_items`, is refused here: `read_cfg` states a `max_items` that counts them.
pub fn encode(
    comptime Format: type,
    comptime T: type,
    arena: *std.heap.FixedBufferAllocator,
    memory: Memory,
    wire: Wire(T),
    writer: *std.Io.Writer,
    comptime serde_cfg: anytype,
    comptime format_cfg: anytype,
    comptime read_cfg: anytype,
) !void {
    _ = comptime encodeArenaSize(Format, T, serde_cfg, read_cfg);
    const mark = arena.end_index;
    defer arena.end_index = mark;
    const value = try fromWire(T, Limited(Format, serde_cfg, read_cfg), arena.allocator(), memory, wire);
    try root.serializeWith(Format, writer, value, serde_cfg, format_cfg);
}

/// The bytes of the arena that `encode(Format, T, ...)` needs for any wire value it accepts: the rebuild of the whole of `T`
/// (`rebuildOwned`, with `max_len` and `.elem` of each field and `max_items` and `max_depth` of `read_cfg`). A list without a `max_len`
/// draws on `max_items`, and with neither it is a compile error.
pub fn encodeArenaSize(comptime Format: type, comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype) usize {
    @setEvalBranchQuota(2_000_000);
    const limits = comptime limitsOf(Format, read_cfg);
    const cost = comptime rebuildOwned(T, .{}, serde_cfg, limits, 0);
    const size = comptime listsOf(cost, limits, true) +| literalsOf(cost, limits);
    if (size >= std.math.maxInt(usize)) @compileError("the arena bound does not fit this target's usize: " ++ @typeName(T));
    return @intCast(size);
}

/// A wire value as a typed-layer field: reads a `T` through the decode hook, so a message that holds
/// fixed-layout parts can be read by `typed.deserialize` as a whole. The hook places the value with `toWire`, in the memory that
/// a caller sets on a CBOR or JSON deserializer it builds itself (`d.wire_memory = &memory`); without one it is
/// `error.OffsetOutOfRange`. The deserializer's allocator must be a fixed buffer, as nothing is freed, and a region of the memory
/// must hold it.
pub fn Hooked(comptime T: type) type {
    return HookedWith(T, .{});
}

/// `Hooked` that reads `T` with `serde_cfg`, as a call site's config for it.
pub fn HookedWith(comptime T: type, comptime serde_cfg: anytype) type {
    return struct {
        value: Wire(T),

        pub fn zerdeDecode(allocator: Allocator, reader: anytype) anyerror!@This() {
            // The reader's limits are not known here, so each default that any typed read fills is checked.
            comptime assertDefaults(T, serde_cfg, limitsOf(cbor, .{}));
            const memory = reader.wireMemory() orelse return error.OffsetOutOfRange;
            const value = try reader.readTyped(T, allocator, serde_cfg);
            var self: @This() = undefined;
            try toWire(T, allocator, memory.*, value, &self.value);
            return self;
        }
    };
}

/// Where a member is in its parent and what it holds.
pub const Member = struct {
    /// The Zig field or variant name.
    name: []const u8,
    /// The wire key the typed layer reads and writes it under.
    wire: meta.FieldKey,
    /// Bytes from the start of the parent struct (or union payload, which starts at 0).
    offset: usize,
    node: Node,
};

/// The layout of one wire type.
pub const Node = struct {
    kind: reflect.Kind,
    size: usize,
    alignment: usize,
    /// The members of a struct, or the variants of a union (in tag order; offsets are into the
    /// payload, and a variant without payload has size 0).
    members: []const Member = &.{},
    /// The element of a list (what its span points at), an array or an optional.
    element: ?*const Node = null,
    /// A list or array's element count (an array only).
    len: usize = 0,
    /// An optional's value offset; its presence byte is at 0. A union's payload offset; its tag is at 0.
    value_offset: usize = 0,
};

/// The layout of `Wire(T)`, with the offset of every member, for a generator of accessors.
pub fn describe(comptime T: type, comptime cfg: anytype) Node {
    @setEvalBranchQuota(200_000);
    const W = Wire(T);
    const kind = comptime reflect.kindOf(T);
    switch (kind) {
        .list => {
            const element = comptime describe(@typeInfo(T).pointer.child, cfg);
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .element = &element };
        },
        .array => {
            const element = comptime describe(@typeInfo(T).array.child, cfg);
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .element = &element, .len = @typeInfo(T).array.len };
        },
        .optional => {
            const element = comptime describe(@typeInfo(T).optional.child, cfg);
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .element = &element, .value_offset = @offsetOf(W, "value") };
        },
        .@"struct" => {
            const info = reflect.fields(T, cfg);
            comptime var members: [info.len]Member = undefined;
            inline for (info, 0..) |field, index| {
                members[index] = .{ .name = field.name, .wire = field.wire, .offset = @offsetOf(W, field.name), .node = describe(field.type, cfg) };
            }
            const final = members;
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .members = &final };
        },
        .@"union" => {
            const info = reflect.variants(T, cfg);
            comptime var members: [info.len]Member = undefined;
            inline for (info, 0..) |variant, index| {
                members[index] = .{
                    .name = variant.name,
                    .wire = variant.wire,
                    .offset = 0,
                    .node = if (variant.type == void) .{ .kind = .none, .size = 0, .alignment = 1 } else describe(variant.type, cfg),
                };
            }
            const final = members;
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .members = &final, .value_offset = @offsetOf(W, "payload") };
        },
        // The span of the pairs is at offset 0, and counts them.
        .sorted_map => {
            const element = comptime describe(T.Entry, cfg);
            return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W), .element = &element };
        },
        .bool, .int, .float, .text, .byte_string, .byte_array, .raw, .native, .timestamp, .uuid, .pointer, .@"enum", .@"packed", .hook, .none => return .{ .kind = kind, .size = @sizeOf(W), .alignment = @alignOf(W) },
    }
}

// ---- the arena a decode needs -----------------------------------------------------------------------------------

const Limits = struct {
    /// What the config limits, or null where it does not: a limit that is absent is not a number.
    max_items: ?u64,
    max_string_len: ?u64,
    max_input_bytes: ?u64,
    max_depth: u64,
    /// A strict CBOR read: definite lengths only, so no list grows and no string is rewritten.
    strict: bool,
    /// A resumable read (`Resumable`): every string and `Raw` is copied into the output, since the chunk it came in is gone.
    copy: bool = false,
    /// With `copy`, a text and a byte string are left in the stream (`StreamResumable`): they cost nothing, but for a sorted map's keys.
    in_stream: bool = false,
};

fn optionalOf(comptime cfg: anytype, comptime name: []const u8) ?u64 {
    return if (meta.namesLimit(@TypeOf(cfg), name)) @as(u64, meta.limitOf(cfg, name)) else null;
}

/// The limits of a read of `Format`. Every entry point that takes a format asks here first, so this is where another format is
/// refused: a wire read and write take CBOR or JSON.
fn limitsOf(comptime Format: type, comptime format_cfg: anytype) Limits {
    if (Format != cbor and Format != json) @compileError("a wire layout is read and written in zerde.cbor or zerde.json, not in " ++ @typeName(Format));
    comptime meta.checkOptions(Format.ReadConfig, format_cfg, &.{});
    const has_mode = meta.hasField(@TypeOf(format_cfg), "mode");
    if (has_mode and Format != cbor) @compileError("`mode` is a CBOR read setting; the format here is " ++ @typeName(Format));
    return .{
        .max_items = optionalOf(format_cfg, "max_items"),
        .max_string_len = optionalOf(format_cfg, "max_string_len"),
        .max_input_bytes = optionalOf(format_cfg, "max_input_bytes"),
        .max_depth = meta.limitOf(format_cfg, "max_depth"),
        .strict = has_mode and @field(format_cfg, "mode") == cbor.Mode.strict,
    };
}

/// The smaller of two limits, where either may be absent.
fn tighter(a: ?u64, b: ?u64) ?u64 {
    if (a) |x| return if (b) |y| @min(x, y) else x;
    return b;
}

/// What a field's own `max_len` and the config's limit allow, or null for no bound.
fn fieldLimit(comptime bounds: meta.Bounds, limit: ?u64) ?u64 {
    return tighter(ownBound(bounds), limit);
}

/// A resource a decode takes: `fixed` bytes (or instances) that do not depend on how many items the
/// input has, and `pool` of them for each item of the shared `max_items` budget. A list with a
/// `max_len` of its own is charged in full, per element of the list that holds it. A list with none
/// draws on the one budget the whole input has, so lists nested in it do not multiply it: `pool` is how
/// much the worst use of one item costs, and combines by the most, not the sum.
const Amount = struct {
    fixed: u64 = 0,
    pool: u64 = 0,

    fn plus(a: Amount, b: Amount) Amount {
        return .{ .fixed = a.fixed +| b.fixed, .pool = @max(a.pool, b.pool) };
    }

    fn times(a: Amount, n: u64) Amount {
        return .{ .fixed = a.fixed *| n, .pool = a.pool };
    }

    fn most(a: Amount, b: Amount) Amount {
        return .{ .fixed = @max(a.fixed, b.fixed), .pool = @max(a.pool, b.pool) };
    }

    /// With every item of the budget at most `items` of it.
    fn total(a: Amount, comptime items: u64) u64 {
        return a.fixed +| a.pool *| items;
    }
};

/// What a decode takes of the arena, by what it is spent on, because each has its own limit:
///
/// - `lists`: the arrays of lists (the wire arrays);
/// - `text`: the bytes of strings that are not borrowed from the input, which are the escaped ones
///   (JSON), the chunked ones (CBOR) and the bytes JSON decodes from base64, never a definite
///   CBOR string or a plain JSON one, and never a `Raw` item; each is written once at its exact size;
/// - `scratch`: what the reader keeps to check a `Raw` item, reused from one to the next, so the
///   most of any one and not their sum;
/// - `defaults`: the copies of the declared defaults of fields the input does not name, which no
///   limit of the input's text bounds;
/// - the largest of the lists, the strings and the defaults of one struct, and the literals that one element of a list holds, for
///   bounds that do not depend on the fields: no more of each exist than the items of the input allow (`amountOf`).
///
/// The sums and products saturate: a recursive type multiplies the `max_len` of its lists once for each level, past any
/// integer, where `max_items` or `max_input_bytes` may still bound the read.
const Cost = struct {
    lists: Amount = .{},
    text: Amount = .{},
    defaults: Amount = .{},
    /// The arrays `fromWire` allocates for the literals' types (`typed.isTextLiteral`), which `lists` and its budget do not count.
    literals: Amount = .{},
    scratch: u64 = 0,
    /// The most any validator of a `Raw` allocates for one item (`Bounds.validate_bytes`): in `scratch`, or in `output` for a resumable read.
    validate: u64 = 0,
    list_size: u64 = 0,
    list_align: u64 = 0,
    /// The longest string or `Raw` that `text` counts.
    longest_text: u64 = 0,
    /// The most the declared defaults of one struct take.
    largest_default: u64 = 0,
    /// The literals that the value holds by value, and the most that one element of a list in it holds by value.
    value_literals: u64 = 0,
    element_literals: u64 = 0,

    fn plus(a: Cost, b: Cost) Cost {
        var out = a.most(b);
        out.lists = a.lists.plus(b.lists);
        out.text = a.text.plus(b.text);
        out.defaults = a.defaults.plus(b.defaults);
        out.literals = a.literals.plus(b.literals);
        out.value_literals = a.value_literals +| b.value_literals;
        return out;
    }

    fn times(a: Cost, n: u64) Cost {
        var out = a;
        out.lists = a.lists.times(n);
        out.text = a.text.times(n);
        out.defaults = a.defaults.times(n);
        out.literals = a.literals.times(n);
        out.value_literals = a.value_literals *| n;
        return out;
    }

    fn most(a: Cost, b: Cost) Cost {
        return .{
            .lists = a.lists.most(b.lists),
            .text = a.text.most(b.text),
            .defaults = a.defaults.most(b.defaults),
            .literals = a.literals.most(b.literals),
            .scratch = @max(a.scratch, b.scratch),
            .validate = @max(a.validate, b.validate),
            .list_size = @max(a.list_size, b.list_size),
            .list_align = @max(a.list_align, b.list_align),
            .longest_text = @max(a.longest_text, b.longest_text),
            .largest_default = @max(a.largest_default, b.largest_default),
            .value_literals = @max(a.value_literals, b.value_literals),
            .element_literals = @max(a.element_literals, b.element_literals),
        };
    }
};

/// The most `growth` costs for one item of the shared budget: a list of `k` items uses `k + 1` of
/// it (its own place and its elements), and costs most per item just after it grew, so the ratio is
/// taken at one item and at each capacity boundary up to `budget` items.
fn growthPerItem(budget: u64, size: u64, alignment: u64) u64 {
    const init = @max(1, 128 / size);
    var worst = (growth(1, size, alignment) + 1) / 2;
    var capacity: u64 = 0;
    while (capacity < budget) {
        capacity = (capacity + 1) + ((capacity + 1) / 2 + init);
        const k = capacity + 1;
        worst = @max(worst, (growth(k, size, alignment) + k) / (k + 1));
    }
    return worst;
}

/// The bytes of a list of `n` items in a read: `growth` for one that is built as it is read, and the
/// exact size for one a strict CBOR read allocates once, since it states its length up front.
fn listBytes(n: u64, size: u64, alignment: u64, strict: bool) u64 {
    if (!strict) return growth(n, size, alignment);
    return if (n == 0) 0 else n *| size +| (alignment - 1);
}

/// `growthPerItem` for `listBytes`: a list of `k` items takes `k * size + alignment - 1` of `k + 1`.
fn listPerItem(budget: u64, size: u64, alignment: u64, strict: bool) u64 {
    if (!strict) return growthPerItem(budget, size, alignment);
    return size + alignment;
}

fn bound(comptime name: []const u8, comptime limit: ?u64, comptime what: []const u8) u64 {
    return limit orelse @compileError(what ++ " has no bound a decode can rely on: " ++ name);
}

/// Which read a size is for.
pub const SizeMode = union(enum) {
    /// `decode` of a whole input in this format, `zerde.cbor` or `zerde.json`.
    whole: type,
    /// `Resumable`.
    resumable,
    /// `StreamResumable`.
    stream,
};

/// The bytes of the two buffers of a read: `output` holds what the wire value points at outside the input, `scratch` what the
/// reader keeps while it reads.
pub const Sizes = struct {
    output: usize,
    scratch: usize,

    /// The bytes of the two together.
    pub fn total(self: Sizes) usize {
        return self.output + self.scratch;
    }
};

/// An upper bound of the bytes a read of `T` takes, so that buffers of exactly these sizes are enough for any input the config
/// allows. It is computed at comptime from the bounds of `T` (`max_len` and `.elem` of each field) and from `format_cfg`:
/// `max_items` (the items of the whole input, which bounds every list that has no `max_len`, and all lists together),
/// `max_string_len`, `max_depth` and `max_input_bytes`, which `decode` enforces.
///
/// `output` holds the arrays, the rewritten strings, the copies of declared defaults, and the rebuild of a struct's `check`: a
/// struct with a `check` is checked on a typed copy of itself, rebuilt from the wire layout (`WireSink.check`) once the read has
/// filled the output for it, so the bound adds the largest such rebuild. A field the input does not name takes a copy of its
/// declared default, so the bound adds the exact size of each default (per item of `max_items` in a list without a `max_len`).
/// `scratch` is empty for a strict CBOR read and for JSON without a `Raw`; otherwise it holds the key records of a lenient CBOR
/// `Raw` (`cbor.itemScratch`), or the recorded names of a JSON `Raw` and the strings it decodes (`json.itemScratch`), and the
/// largest `validate_bytes` of any `Raw` validator, the block a validator runs on (`typed.runValidate`).
///
/// In a `whole` read a string that is borrowed from the input (a definite CBOR string, a JSON string without an escape) and a
/// `Raw` item cost nothing: their span points into the input. Only what is rewritten costs. Each such string is measured first
/// and written once, so it costs what it holds and nothing more while it is built. With `max_input_bytes` the strings together
/// hold at most the input (an escape takes two bytes of input or more for one, a chunk only adds a head, base64 decodes to three
/// quarters of its text), and no string is longer than the input, if that is less than the sum of the fields' own bounds. A list
/// costs the capacities an array list grows through, per list; lists together are charged at most `max_items` items, which is
/// less than the sum of their `max_len` when those are generous.
///
/// Each string and each struct that takes its defaults is an item too, so with `max_items` the strings are charged at most that
/// many times the longest of them, and the defaults at most that many times what one struct's take; the same holds for the
/// defaults and the literals that the rebuild of a `check` allocates. A `resumable` or `stream` read holds its input to the
/// default `max_input_bytes` where the config names none, and so the strings it copies.
///
/// A strict read (`mode = .strict`, which is refused for another
/// format) is charged no rewritten text and exact lists.
///
/// A `resumable` read copies every string, byte string and `Raw` into `output` as it arrives, each in an allocation of exactly
/// its length (a `Raw`'s grows in place to at most its bound and is cut to its length), so they are charged where a whole strict
/// read charges nothing; the arrays are charged as it charges them, `scratch` is empty, since the reader's state is in the
/// `Resumable`, and the block of a validator comes off the end of `output` for the length of the call. Every string must have a
/// bound (`max_len`, or `max_string_len`), a `Raw` as well, and a `SortedMap`'s keys the config's `max_string_len`. A `json.Raw`
/// is a compile error, since a resumable read takes CBOR. `format_cfg` must say `mode = .strict`, here and for `stream`.
///
/// A `stream` read leaves a text and a byte string in the stream, so they cost nothing; the arrays, the `Raw` items and a sorted
/// map's keys are charged as a resumable read charges them. A type with none of the latter is bounded by its arrays alone,
/// however long its strings are. A struct with a `check` must hold no text or byte string, since the check rebuilds the struct
/// from the output and could not see one that is still in the stream (a compile error); a `Raw` and a sorted map's keys are in
/// the output, and a check reads them.
///
/// A key is never allocated: a union's variant and a struct's field are matched where the key is read, into a buffer as long as
/// the longest name. A pointer has no wire layout.
///
/// It is a compile error when something a read reaches has no bound, when a struct that the read takes a map for accepts unknown
/// members (they would cost without limit: set `deny_unknown_fields`), or when it collects extras. A strict read takes no map
/// for a struct by position.
pub fn sizes(comptime mode: SizeMode, comptime T: type, comptime serde_cfg: anytype, comptime format_cfg: anytype) Sizes {
    return comptime switch (mode) {
        .whole => |Format| computeSizes(Format, T, serde_cfg, format_cfg, false, false),
        .resumable => computeSizes(cbor, T, serde_cfg, format_cfg, true, false),
        .stream => computeSizes(cbor, T, serde_cfg, format_cfg, true, true),
    };
}

/// A resumable decode (see `resumable.Reading`) into `Wire(T)` in a caller region: strict CBOR fed in chunks, the arrays and every
/// string copied into `output`, which is `sizes(.resumable, ...).output` bytes for any input the config allows. Spans are offsets
/// from `base` as in `decode`, and point into `output` only, since no chunk is kept. No part of it points at another, so it
/// can be moved between two calls; `output` stays where it is. A decode that fails is not undone: `output` is the caller's to reuse.
pub fn Resumable(comptime T: type, comptime serde_cfg: anytype, comptime cbor_cfg: anytype) type {
    return ResumableIn(T, serde_cfg, cbor_cfg, false);
}

/// `Resumable` that leaves a text and a byte string in the stream: the stream is what the caller keeps whole (in JavaScript, the frame),
/// and the decode keeps none of it. The span of a text or a byte string is `{ offset = its first byte's position in the stream from
/// the stream's first byte, len }` (`error.OffsetOutOfRange` past 4 GiB), text checked as UTF-8 a piece at a time as it passes; the span of
/// an array, a `Raw` (copied, and checked once whole) or a sorted map's key (copied, to compare it with the next) is an offset
/// from `base` into `output`, which is `sizes(.stream, ...).output` bytes. Which of the two a span is follows from its field's type.
pub fn StreamResumable(comptime T: type, comptime serde_cfg: anytype, comptime cbor_cfg: anytype) type {
    return ResumableIn(T, serde_cfg, cbor_cfg, true);
}

fn ResumableIn(comptime T: type, comptime serde_cfg: anytype, comptime cbor_cfg: anytype, comptime in_stream: bool) type {
    if (in_stream) comptime assertStreamChecks(T, serde_cfg, limitsOf(cbor, cbor_cfg));
    comptime assertDefaults(T, serde_cfg, limitsOf(cbor, cbor_cfg));
    const Reading = resumable.Reading(WireSink, T, serde_cfg, cbor_cfg, if (in_stream) .in_stream else .copied);

    return struct {
        output: []u8,
        base: usize,
        /// The bytes of `output` that are used.
        used: usize = 0,
        reading: Reading,

        const Self = @This();

        pub fn init(output: []u8, base: usize) Self {
            return .{ .output = output, .base = base, .reading = Reading.init() };
        }

        /// The next chunk, all of it; says whether the value is complete (`resumable.Reading.feed`).
        pub fn feed(self: *Self, bytes: []const u8) anyerror!bool {
            // What points into the decoder is made for the call, so that the decoder can move between two.
            var arena = std.heap.FixedBufferAllocator.init(self.output);
            arena.end_index = self.used;
            defer self.used = arena.end_index;
            const regions = [1][]const u8{self.output};
            const sink: WireSink = .{ .memory = .{ .base = self.base, .regions = &regions }, .arena = &arena };
            return self.reading.feed(sink, arena.allocator(), bytes);
        }

        /// The value and the bytes of `output` it uses, once `feed` has said it is complete.
        pub fn finish(self: *Self) anyerror!Decoded(T) {
            const value = try self.reading.finish();
            return .{ .value = value, .used = self.used };
        }
    };
}

fn computeSizes(comptime Format: type, comptime T: type, comptime serde_cfg: anytype, comptime format_cfg: anytype, comptime copy: bool, comptime in_stream: bool) Sizes {
    @setEvalBranchQuota(2_000_000);
    const limits = comptime blk: {
        var found = limitsOf(Format, format_cfg);
        if (copy and !found.strict) @compileError("a resumable read reads strict CBOR: set mode = .strict");
        found.copy = copy;
        found.in_stream = in_stream;
        break :blk found;
    };
    const cost = comptime typedOwned(T, .{}, serde_cfg, limits, 0);
    const slack = 256;
    const items = limits.max_items;

    // Arrays of lists: from the fields, and, where the items are bounded, from the budget alone.
    const lists = listsOf(cost, limits, limits.strict);

    // Text that is rewritten or copied: each string is an item, and every byte of it comes from the input, once: an escape takes two
    // or more bytes of input for one, chunks only add heads, and base64 decodes to three quarters. A resumable read holds its input
    // to `max_input_bytes` also where the config does not name it.
    var text = amountOf(cost.text, items, cost.longest_text, limits);
    const input: ?u64 = if (copy) meta.limitOf(format_cfg, "max_input_bytes") else limits.max_input_bytes;
    if (input) |most| text = @min(text, most);

    // Each struct that takes its declared defaults is an item.
    const defaults = amountOf(cost.defaults, items, cost.largest_default, limits);

    // A `check` rebuilds the struct it checks from the wire layout, after the read has filled the output for that subtree.
    if (in_stream) comptime assertStreamChecks(T, serde_cfg, limits);
    const check = comptime checkBytes(T, serde_cfg, limits, 0);
    // A validator's block is taken from the reader's memory, which is `scratch`; a resumable read has none, and takes it from the end of `output`.
    const scratch = cost.scratch + if (limits.copy) 0 else cost.validate;
    const output = lists +| text +| defaults +| check +| (if (limits.copy) cost.validate else 0) +| slack;
    if (output +| scratch >= std.math.maxInt(usize)) @compileError("the arena bound does not fit this target's usize: " ++ @typeName(T));
    return .{ .output = @intCast(output), .scratch = @intCast(scratch) };
}

/// The bytes the lists of `cost` take. `strict` says that each list is allocated once, at its exact size.
fn listsOf(comptime cost: Cost, comptime limits: Limits, comptime strict: bool) u64 {
    const count = if (cost.list_size == 0) null else limits.max_items;
    const per_item = if (count) |budget| listPerItem(budget, cost.list_size, cost.list_align, strict) else 0;
    return amountOf(cost.lists, count, per_item, limits);
}

/// The bytes of the arrays of literals that a rebuild of `cost` makes. Each literal lies by value in the root or in one element of a
/// list, and a rebuild holds no more elements than `max_items`.
fn literalsOf(comptime cost: Cost, comptime limits: Limits) u64 {
    const holders = if (limits.max_items) |items| items +| 1 else null;
    return amountOf(cost.literals, holders, @max(cost.value_literals, cost.element_literals), limits);
}

/// The bytes an `amount` of a `Cost` takes: per field, and, for the elements of a list without a `max_len`, per item of the budget.
/// Where the limits give a `count` of the things that take them, each at most `each`, they take no more than that either,
/// whatever the fields multiply to. Every part of a size that is a sum over the input goes through here.
fn amountOf(comptime amount: Amount, comptime count: ?u64, comptime each: u64, comptime limits: Limits) u64 {
    const of_fields = if (amount.pool == 0) amount.fixed else amount.total(bound("limits.max_items", limits.max_items, "the items of the input"));
    return if (count) |n| @min(of_fields, n *| each) else of_fields;
}

/// The declared default of field `name` of `T` that a read under `limits` can place, or null: one fills only the member a map
/// leaves out.
fn placedDefault(comptime T: type, comptime name: []const u8, comptime limits: Limits) ?@FieldType(T, name) {
    if (!takesMap(T, limits)) return null;
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_attrs) |field_name, attrs| {
        if (std.mem.eql(u8, field_name, name)) return attrs.defaultValue(@FieldType(T, name));
    }
    unreachable;
}

/// What the default `value` takes where it is placed, each allocation with what its alignment can cost: by `toWire`, which copies
/// everything a span points at that no region holds, or with `rebuilt` by `fromWire`, which allocates only the lists that are
/// not lists of scalars.
///
/// A default that `toWire` places (not `rebuilt`) is checked here as that write checks it, with the same functions, so that the
/// read that places it cannot fail on it: what no write takes is a compile error that names the field, `named`. `depth` is the
/// containers of the default around `value`.
fn placedBytes(comptime T: type, comptime value: T, comptime rebuilt: bool, comptime named: []const u8, comptime depth: usize) u64 {
    @setEvalBranchQuota(1_000_000);
    const inner = depth + reflect.levels(T);
    var total: u64 = 0;
    switch (comptime reflect.kindOf(T)) {
        // A rebuild makes the array of a literal's type, and a slice aliases the copy that the read made.
        .text => if (!rebuilt) {
            if (!bulk.validUtf8(value)) refuseDefault("its text is not UTF-8", named);
            total += value.len;
        } else if (comptime @typeInfo(T).pointer.size == .one) {
            total += @sizeOf(@typeInfo(T).pointer.child);
        },
        .byte_string => if (!rebuilt) {
            total += value.bytes.len;
        },
        .raw => if (!rebuilt) {
            switch (T.zerde_raw_format) {
                .cbor => cbor.verifyItem(value.bytes, false, false, depth) catch |err| refuseDefault("its Raw is not one item: " ++ @errorName(err), named),
                .json => json.verifyText(value.bytes, depth) catch |err| refuseDefault("its Raw is not one item: " ++ @errorName(err), named),
            }
            total += value.bytes.len;
        },
        .timestamp => if (!rebuilt) {
            _ = value.split() catch refuseDefault("its time is out of range", named);
        },
        .sorted_map => {
            const entries = value.entries;
            if (entries.len != 0) {
                const Item = if (rebuilt) T.Entry else Wire(T.Entry);
                total += entries.len * @sizeOf(Item) + @alignOf(Item) - 1;
            }
            for (entries, 0..) |entry, index| {
                if (!rebuilt and index > 0) sorted.checkNext(entries[index - 1].key, entry.key) catch |err| refuseDefault("its sorted map is out of order: " ++ @errorName(err), named);
                total += placedBytes([]const u8, entry.key, rebuilt, named, inner);
                total += placedBytes(T.Value, entry.value, rebuilt, named, inner);
            }
        },
        .list => {
            const Elem = @typeInfo(T).pointer.child;
            if (value.len != 0) {
                if (comptime isScalarList(Elem)) {
                    if (!rebuilt) total += value.len * @sizeOf(Elem) + @alignOf(Elem) - 1;
                } else {
                    const Item = if (rebuilt) Elem else Wire(Elem);
                    total += value.len * @sizeOf(Item) + @alignOf(Item) - 1;
                    for (value) |item| total += placedBytes(Elem, item, rebuilt, named, inner);
                }
            }
        },
        .array => for (value) |item| {
            total += placedBytes(@typeInfo(T).array.child, item, rebuilt, named, inner);
        },
        .optional => if (value) |present| {
            total += placedBytes(@typeInfo(T).optional.child, present, rebuilt, named, depth);
        },
        .@"struct" => inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FieldType| {
            if (!rebuilt and meta.isExtrasField(T, name)) {
                const bytes = typed.extrasBytes(@field(value, name));
                if (bytes.len != 0) {
                    const Item = if (@typeInfo(FieldType) == .optional) @typeInfo(FieldType).optional.child else FieldType;
                    const declared = typed.declaredKeys(T, @typeInfo(T).@"struct", .{});
                    switch (Item.zerde_raw_format) {
                        .cbor => cbor.verifyExtras(bytes, depth, declared) catch |err| refuseDefault("its extras are not a map that a write takes: " ++ @errorName(err), named),
                        .json => json.verifyExtras(bytes, depth, declared) catch |err| refuseDefault("its extras are not an object that a write takes: " ++ @errorName(err), named),
                    }
                    total += bytes.len;
                }
            } else {
                total += placedBytes(FieldType, @field(value, name), rebuilt, named, inner);
            }
        },
        .@"union" => switch (value) {
            inline else => |payload| if (@TypeOf(payload) != void) {
                total += placedBytes(@TypeOf(payload), payload, rebuilt, named, inner);
            },
        },
        .bool, .int, .float, .byte_array, .@"enum", .@"packed", .uuid, .pointer, .hook, .none, .native => {},
    }
    if (!rebuilt and inner > max_open_containers) refuseDefault("it nests more than 128 containers", named);
    return total;
}

fn refuseDefault(comptime cause: []const u8, comptime named: []const u8) noreturn {
    @compileError("a wire read places a declared default, and no write takes this one (" ++ cause ++ "); an optional field states an absent item with null: " ++ named);
}

/// A type that a value of the walked type holds, and the containers around it where it is nearest to the root.
const Held = struct { type: type, depth: u64 };

/// `T` and each type that a value of it holds inside at most `max_depth` containers, each one time: a type that recurses through more
/// than one member has two paths to the power of its depth.
fn heldTypes(comptime T: type, comptime cfg: anytype, comptime max_depth: u64) []const Held {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var held: []const Held = &.{};
        var layer: []const type = &.{T};
        var depth: u64 = 0;
        while (layer.len != 0 and depth <= max_depth) : (depth += 1) {
            var below: []const type = &.{};
            var at: usize = 0;
            walk: while (at < layer.len) : (at += 1) {
                for (held) |known| {
                    if (known.type == layer[at]) continue :walk;
                }
                held = held ++ &[_]Held{.{ .type = layer[at], .depth = depth }};
                for (reflect.children(layer[at], .{}, cfg)) |child| {
                    // What opens no container holds its value at its own depth.
                    if (reflect.levels(layer[at]) == 0) layer = layer ++ &[_]type{child.type} else below = below ++ &[_]type{child.type};
                }
            }
            layer = below;
        }
        return held;
    }
}

/// The compile errors of a wire read of `T` for its declared defaults: each that the read can place is one that a write takes.
/// A default is checked on its own, whatever holds it.
fn assertDefaults(comptime T: type, comptime cfg: anytype, comptime limits: Limits) void {
    @setEvalBranchQuota(1_000_000);
    for (heldTypes(T, cfg, limits.max_depth)) |held| {
        for (reflect.children(held.type, .{}, cfg)) |child| {
            if (child.role == .field) if (placedDefault(held.type, child.name, limits)) |value| {
                _ = placedBytes(child.type, value, false, @typeName(held.type) ++ "." ++ child.name, 0);
            };
        }
    }
}

/// `function` of `args`, computed one time, however many paths of types lead to it. The compiler keeps one type for each set of
/// arguments and analyzes its declaration once, with a branch count of its own. It keeps the result of a call too, but counts
/// its branches again at each use, so a walk by calls alone counts 2 to the power of its depth for a type that recurses through
/// two members, and does not compile. A walk asks here for each value of a value that holds several (the fields of a struct,
/// the payloads of a union); where a value holds one that holds others (a sorted map too, whose key holds none), a call adds
/// nothing to the count.
fn Once(comptime function: anytype, comptime args: anytype) type {
    return struct {
        const value = @call(.auto, function, args);
    };
}

/// What `fromWire` allocates to rebuild one value of `T` from its wire layout (`WireSink.check` does it for a struct with a
/// `check`): `typedOwned`'s list algebra over the typed element sizes. A list of non-scalar elements is allocated once, at the exact
/// size of its elements as the typed layer holds them, which can be twice their wire size; text, bytes, `Raw` and a scalar list
/// alias the memory the spans name and cost nothing. A list of packed structs is not a scalar list, so it costs its elements.
fn rebuildOwned(comptime T: type, comptime bounds: meta.Bounds, comptime cfg: anytype, comptime limits: Limits, comptime depth: u64) Cost {
    @setEvalBranchQuota(1_000_000);
    if (depth > limits.max_depth) return .{};
    const inner = depth + reflect.levels(T);
    return switch (comptime reflect.kindOf(T)) {
        .bool, .int, .float, .byte_array, .@"enum", .@"packed", .byte_string, .raw, .timestamp, .uuid, .hook, .none, .native => .{},
        // A slice aliases the memory its span names; a literal's type is an array of its own, with the sentinel.
        .text => if (comptime @typeInfo(T).pointer.size == .one) blk: {
            const size = @sizeOf(@typeInfo(T).pointer.child);
            break :blk .{ .literals = .{ .fixed = size }, .value_literals = size };
        } else .{},
        .list => blk: {
            const item = reflect.children(T, bounds, cfg)[0];
            if (comptime isScalarList(item.type)) break :blk .{};
            break :blk rebuiltList(item.type, bounds, rebuildOwned(item.type, item.bounds, cfg, limits, inner), limits);
        },
        .sorted_map => blk: {
            var entry: Cost = .{};
            for (reflect.children(T, bounds, cfg)) |child| entry = entry.plus(rebuildOwned(child.type, child.bounds, cfg, limits, inner));
            break :blk rebuiltList(T.Entry, bounds, entry, limits);
        },
        .array => blk: {
            const item = reflect.children(T, bounds, cfg)[0];
            break :blk rebuildOwned(item.type, item.bounds, cfg, limits, inner).times(@typeInfo(T).array.len);
        },
        .optional => blk: {
            const target = reflect.children(T, bounds, cfg)[0];
            break :blk rebuildOwned(target.type, target.bounds, cfg, limits, inner);
        },
        .pointer => @compileError("a pointer has no wire layout: " ++ @typeName(T)),
        .@"struct" => blk: {
            var total: Cost = .{};
            var own_defaults: u64 = 0;
            for (reflect.children(T, bounds, cfg)) |field| {
                total = total.plus(Once(rebuildOwned, .{ field.type, field.bounds, cfg, limits, inner }).value);
                if (placedDefault(T, field.name, limits)) |value| own_defaults += placedBytes(field.type, value, true, @typeName(T) ++ "." ++ field.name, 0);
            }
            total.defaults.fixed +|= own_defaults;
            total.largest_default = @max(total.largest_default, own_defaults);
            break :blk total;
        },
        .@"union" => blk: {
            var most: Cost = .{};
            for (reflect.children(T, bounds, cfg)) |payload| most = most.most(Once(rebuildOwned, .{ payload.type, payload.bounds, cfg, limits, inner }).value);
            break :blk most;
        },
    };
}

/// What the rebuild of a list of `Elem` with the bounds `bounds` costs, where one item costs `element` besides its place.
fn rebuiltList(comptime Elem: type, comptime bounds: meta.Bounds, comptime item: Cost, comptime limits: Limits) Cost {
    // What an item holds by value is in an element, not in the value that holds the list.
    var element = item;
    element.element_literals = @max(item.element_literals, item.value_literals);
    element.value_literals = 0;
    var own: Cost = .{ .list_size = @sizeOf(Elem), .list_align = @alignOf(Elem) };
    if (ownBound(bounds)) |n| {
        own.lists.fixed = listBytes(n, @sizeOf(Elem), @alignOf(Elem), true);
        return own.plus(element.times(n));
    }
    const items = bound("limits.max_items", limits.max_items, "the items of the input");
    own.lists.pool = listPerItem(items, @sizeOf(Elem), @alignOf(Elem), true) +| element.lists.fixed;
    own.defaults.pool = element.defaults.fixed +| element.defaults.pool;
    own.literals.pool = element.literals.fixed +| element.literals.pool;
    return own.plus(.{
        .lists = .{ .pool = element.lists.pool },
        .list_size = element.list_size,
        .list_align = element.list_align,
        .largest_default = element.largest_default,
        .element_literals = element.element_literals,
    });
}

/// The most `fromWire` allocates for the `check` of any struct that `T` reaches and that declares one (0 for none, and for a packed
/// struct, which holds no list). The rebuild runs after the read has filled the output for its subtree and is given back at once, so
/// the largest one is what a region must hold beyond the read's own bytes. The checked struct's own bounds and the limits that reach it
/// apply, and nothing above it does: what it costs is the same wherever it is.
fn checkBytes(comptime T: type, comptime cfg: anytype, comptime limits: Limits, comptime depth: u64) u64 {
    @setEvalBranchQuota(1_000_000);
    if (depth > limits.max_depth) return 0;
    var most: u64 = 0;
    if (comptime reflect.kindOf(T) == .@"struct" and @hasDecl(T, "check")) {
        const cost = rebuildOwned(T, .{}, cfg, limits, depth);
        const defaults = amountOf(cost.defaults, limits.max_items, cost.largest_default, limits);
        most = listsOf(cost, limits, true) +| defaults +| literalsOf(cost, limits);
    }
    for (reflect.children(T, .{}, cfg)) |child| most = @max(most, Once(checkBytes, .{ child.type, cfg, limits, depth + reflect.levels(T) }).value);
    return most;
}

/// Whether the default `value` holds a text or byte string that is not empty, other than a sorted map's key. Its span would be
/// read as a stream position, and a default is not in the stream.
fn holdsDefaultText(comptime T: type, comptime value: T) bool {
    @setEvalBranchQuota(1_000_000);
    switch (comptime reflect.kindOf(T)) {
        .text => return value.len != 0,
        .byte_string => return value.bytes.len != 0,
        .list => if (comptime !isScalarList(@typeInfo(T).pointer.child)) {
            for (value) |item| if (holdsDefaultText(@typeInfo(T).pointer.child, item)) return true;
        },
        .array => for (value) |item| {
            if (holdsDefaultText(@typeInfo(T).array.child, item)) return true;
        },
        .optional => if (value) |present| return holdsDefaultText(@typeInfo(T).optional.child, present),
        .@"struct" => inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FieldType| {
            if (holdsDefaultText(FieldType, @field(value, name))) return true;
        },
        // A key is copied into the output.
        .sorted_map => for (value.entries) |entry| {
            if (holdsDefaultText(T.Value, entry.value)) return true;
        },
        .@"union" => switch (value) {
            inline else => |payload| if (@TypeOf(payload) != void) return holdsDefaultText(@TypeOf(payload), payload),
        },
        .bool, .int, .float, .byte_array, .raw, .@"enum", .@"packed", .timestamp, .uuid, .pointer, .hook, .none, .native => {},
    }
    return false;
}

/// The compile error of `StreamResumable`: a struct that declares `check` and holds a text or byte string that stays in the stream. Its check
/// rebuilds the struct from the output region, which has no such bytes (a span holds a stream offset), so it would read other bytes.
/// Walks the types that `T` holds within `max_depth`; a `Raw` and a sorted map's key are in the output and are no fault.
fn assertStreamChecks(comptime T: type, comptime cfg: anytype, comptime limits: Limits) void {
    @setEvalBranchQuota(1_000_000);
    for (heldTypes(T, cfg, limits.max_depth)) |held| {
        if (comptime reflect.kindOf(held.type) == .@"struct" and @hasDecl(held.type, "check")) {
            if (comptime holdsStreamText(held.type, cfg, limits.max_depth - held.depth)) {
                @compileError("a check cannot read text or bytes that stay in the stream (`StreamResumable`), and this one's struct holds some: " ++ @typeName(held.type));
            }
        }
        for (reflect.children(held.type, .{}, cfg)) |child| {
            if (child.role == .field) if (placedDefault(held.type, child.name, limits)) |value| {
                if (holdsDefaultText(child.type, value)) @compileError("a default text has no place in the stream (`StreamResumable`): " ++ @typeName(held.type));
            };
        }
    }
}

/// Whether a value of `T` holds, within `max_depth` containers, a text or a byte string that `StreamResumable` leaves in the stream:
/// any but a sorted map's key, which is copied into the output to be compared with the next. A `Raw` is copied too.
fn holdsStreamText(comptime T: type, comptime cfg: anytype, comptime max_depth: u64) bool {
    for (heldTypes(T, cfg, max_depth)) |held| {
        for (reflect.children(held.type, .{}, cfg)) |child| {
            const kind = reflect.kindOf(child.type);
            if (child.role != .key and (kind == .text or kind == .byte_string) and held.depth + reflect.levels(held.type) <= max_depth) return true;
        }
    }
    return false;
}

/// Whether a read under `limits` takes a map for struct `T`, which may name a member that no field declares and leave one to its
/// default. A strict read takes a struct by position as its array only.
fn takesMap(comptime T: type, comptime limits: Limits) bool {
    return meta.structRepr(T) != .array or !limits.strict;
}

/// The list bound of a field, if it has one of its own: a field's `max_len` is a number of items the
/// field can hold; without it the list draws on the shared budget.
fn ownBound(comptime bounds: meta.Bounds) ?u64 {
    return if (bounds.max_len == (meta.Bounds{}).max_len) null else bounds.max_len;
}

/// What the typed read allocates for one value of `T`, beyond the storage `T` itself takes.
fn typedOwned(comptime T: type, comptime bounds: meta.Bounds, comptime cfg: anytype, comptime limits: Limits, comptime depth: u64) Cost {
    @setEvalBranchQuota(1_000_000);
    // A read refuses nesting deeper than `max_depth`, so a type that recurses through a list is
    // charged down to it and no further.
    if (depth > limits.max_depth) return .{};
    const inner = depth + reflect.levels(T);
    return switch (comptime reflect.kindOf(T)) {
        .bool, .int, .float, .byte_array, .@"enum", .@"packed", .timestamp, .uuid, .hook, .none, .native => .{},
        .text, .byte_string => blk: {
            // A strict read has only definite strings, which it never rewrites: they are spans of the input.
            if (limits.strict and (!limits.copy or limits.in_stream)) break :blk .{};
            // A string with an escape or in chunks is measured first and written once, exactly sized. A byte string is
            // its bytes only: base64 is decoded from the input, or from the unescaped text a chunk at a time.
            const what = comptime if (reflect.kindOf(T) == .text) "a string" else "a byte string";
            // A literal's type is read with its one length.
            const own: ?u64 = comptime if (reflect.kindOf(T) == .text and @typeInfo(T).pointer.size == .one) @typeInfo(@typeInfo(T).pointer.child).array.len else null;
            const limit = if (own) |len| tighter(len, limits.max_string_len) else fieldLimit(bounds, limits.max_string_len);
            const n: u64 = bound(@typeName(T), limit, what);
            break :blk .{ .text = .{ .fixed = n }, .longest_text = n };
        },
        .raw => blk: {
            if (limits.copy and T.zerde_raw_format != .cbor) @compileError("a resumable read reads CBOR, not a " ++ @tagName(T.zerde_raw_format) ++ " Raw item");
            // The validator runs on a block of the bytes it states, which no size function can derive from a function pointer.
            const validate: u64 = if (bounds.validate != null) bounds.validate_bytes orelse 0 else 0;
            // A strict read keeps no record of a key (it compares neighbours, and refuses a composite key that
            // holds a float zero), so a raw item of CBOR costs a strict whole read nothing, and needs no bound.
            if (limits.strict and !limits.copy) break :blk .{ .validate = validate };
            const most = meta.rawLimit(limits.copy, ownBound(bounds), limits.max_string_len, limits.max_input_bytes);
            const n: u64 = bound(@typeName(T), most, "a raw item");
            // A resumable read copies it, whole, into the output.
            if (limits.strict) break :blk .{ .text = .{ .fixed = n }, .longest_text = n, .validate = validate };
            // Checking a raw item records its map keys (`cbor.itemScratch`), and JSON records each member's name and decodes the
            // strings it checks into the reader's memory (`json.itemScratch`); the bound is for either format.
            // The item is itself a container, below the `depth` that hold it.
            const levels = @min(limits.max_depth -| (depth + 1), n / 4 + 1);
            break :blk .{ .scratch = @max(cbor.itemScratch(n, levels), json.itemScratch(n)), .validate = validate };
        },
        .list => blk: {
            // The layout refuses a list it cannot hold, before its size divides anything.
            _ = Wire(T);
            const item = reflect.children(T, bounds, cfg)[0];
            break :blk readList(Wire(item.type), bounds, typedOwned(item.type, item.bounds, cfg, limits, inner), limits);
        },
        .sorted_map => blk: {
            var entry: Cost = .{};
            for (reflect.children(T, bounds, cfg)) |child| {
                // A key is kept even where strings are left in the stream: the next key is compared with it.
                const child_limits: Limits = comptime kept: {
                    var adjusted = limits;
                    if (child.role == .key) adjusted.in_stream = false;
                    break :kept adjusted;
                };
                entry = entry.plus(typedOwned(child.type, child.bounds, cfg, child_limits, inner));
            }
            break :blk readList(Wire(T.Entry), bounds, entry, limits);
        },
        .array => blk: {
            const item = reflect.children(T, bounds, cfg)[0];
            break :blk typedOwned(item.type, item.bounds, cfg, limits, inner).times(@typeInfo(T).array.len);
        },
        .optional => blk: {
            const target = reflect.children(T, bounds, cfg)[0];
            break :blk typedOwned(target.type, target.bounds, cfg, limits, inner);
        },
        .pointer => @compileError("a pointer has no wire layout: " ++ @typeName(T)),
        .@"struct" => blk: {
            if (takesMap(T, limits) and !meta.effectiveDenyUnknownFields(T, cfg)) @compileError("a struct that accepts unknown members has no arena bound; set deny_unknown_fields: " ++ @typeName(T));
            if (meta.extrasField(T) != null) @compileError("a struct with extras has no arena bound: " ++ @typeName(T));
            var total: Cost = .{};
            var own_defaults: u64 = 0;
            for (reflect.children(T, bounds, cfg)) |field| {
                total = total.plus(Once(typedOwned, .{ field.type, field.bounds, cfg, limits, inner }).value);
                if (placedDefault(T, field.name, limits)) |value| own_defaults += placedBytes(field.type, value, false, @typeName(T) ++ "." ++ field.name, 0);
            }
            total.defaults.fixed +|= own_defaults;
            total.largest_default = @max(total.largest_default, own_defaults);
            break :blk total;
        },
        .@"union" => blk: {
            var most: Cost = .{};
            for (reflect.children(T, bounds, cfg)) |payload| most = most.most(Once(typedOwned, .{ payload.type, payload.bounds, cfg, limits, inner }).value);
            break :blk most;
        },
    };
}

/// What a read of a list of the wire items `Item` with the bounds `bounds` takes, where one item costs `element` besides its place.
fn readList(comptime Item: type, comptime bounds: meta.Bounds, comptime element: Cost, comptime limits: Limits) Cost {
    var own: Cost = .{ .list_size = @sizeOf(Item), .list_align = @alignOf(Item) };
    if (ownBound(bounds)) |n| {
        own.lists.fixed = listBytes(n, @sizeOf(Item), @alignOf(Item), limits.strict);
        return own.plus(element.times(n));
    }
    // From the shared budget: each item costs its share of the array and what its own
    // element costs, and one item's worth of what a list nested in it costs.
    const items = bound("limits.max_items", limits.max_items, "the items of the input");
    own.lists.pool = listPerItem(items, @sizeOf(Item), @alignOf(Item), limits.strict) +| element.lists.fixed;
    own.text.pool = element.text.fixed;
    own.defaults.pool = element.defaults.fixed +| element.defaults.pool;
    return own.plus(.{
        .lists = .{ .pool = element.lists.pool },
        .text = .{ .pool = element.text.pool },
        .scratch = element.scratch,
        // The lists nested below are charged against the same budget, at their own element sizes and not at this one's.
        .validate = element.validate,
        .list_size = element.list_size,
        .list_align = element.list_align,
        .longest_text = element.longest_text,
        .largest_default = element.largest_default,
    });
}
