//! Format-independent typed walk.
//!
//! This layer reflects on `T` with `@typeInfo` and drives a format backend
//! through a small serializer/deserializer protocol. The backend knows how to
//! emit or read one concrete format; this file knows how to walk arbitrary Zig
//! data structures.
//!
//! A deserializer refuses an object that names a key twice (`error.DuplicateField`) at the latest when the object ends; the
//! typed layer checks only declared fields (`seen`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic_mod = @import("diagnostic.zig");
const meta = @import("meta.zig");
const reflect = @import("reflect.zig");
const sorted = @import("sorted.zig");
const bulk = @import("bulk.zig");
const resume_read = @import("typed_resume.zig");
const untagged = @import("untagged.zig");
const sizing = @import("sizing.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const Uuid = @import("uuid.zig").Uuid;

pub const Error = Allocator.Error || error{
    UnexpectedType,
    UnknownField,
    MissingField,
    DuplicateField,
    IntegerOverflow,
    /// A finite input does not fit the target float type, so narrowing would give an infinity.
    FloatOutOfRange,
    /// A packed struct's bits name a value the type does not define: a set bit of a field named `_`, or the bits of an
    /// exhaustive-enum field that name no tag, in the struct or one nested in it (`meta.packedFromInt`). A number too wide
    /// for the backing integer is `IntegerOverflow` instead.
    InvalidValue,
    InvalidEnumTag,
    LengthMismatch,
    /// A field's length (`min_len`, `max_len`) is outside its bounds.
    LengthOutOfBounds,
    /// A decode hook left part of its item unread.
    HookIncomplete,
    /// A field's integer value (`min`, `max`) is outside its bounds.
    ValueOutOfRange,
};

/// A variable-length byte string.
///
/// `[]const u8` is text and `[N]u8` is a fixed-length byte string, so a byte string whose length
/// is only known at run time needs its own type for the format to tell the two apart. It is
/// written as a CBOR byte string, a MessagePack `bin`, a BSON binary and in JSON as the serde option
/// `bytes` says (`meta.BytesEncoding`). It is read from the same kind of token, or from a list of
/// integers (`ByteItem`), and never from text where the format has byte strings. `zerde.free`
/// releases it like any other slice.
pub const ByteString = struct {
    bytes: []const u8,
};

/// The formats that keep an item as its bytes.
pub const RawFormat = enum { cbor, json };

/// One data item of one format, validated and kept as its own bytes instead of being decoded:
/// `cbor.Raw` is a CBOR item, `json.Raw` is JSON text. The format is in the type, so a `Raw` of
/// one format cannot be written in another (that does not compile). Reading checks it as the read's
/// mode and limits say (a strict read refuses a non-deterministic item inside it) and returns
/// exactly the bytes that were read; a write checks it again and puts it back, in canonical form
/// when the write is deterministic. `zerde.free` releases it like any slice.
pub fn RawOf(comptime format: RawFormat) type {
    return struct {
        bytes: []const u8,

        pub const zerde_raw_format = format;
    };
}

/// Whether `T` is a `SortedMap`; see `sorted.zig`.
pub const isSortedMap = sorted.isSortedMap;

/// How a serializer writes a `SortedMap`, which is stored in length-first order. `.stored`: as stored, which is the map's order in
/// the format. `.refused`: not at all, because the format's order is another one and sorting needs memory. `.indexed`: in the format's
/// order, through an index the serializer makes (`sortedOrder`) and frees (`freeSortedOrder`). A serializer says it by a decl `sorted_maps`.
pub const SortedMaps = enum { stored, refused, indexed };

/// The formats that have items of their own kind, which a field type names (`bson.ObjectId`) and a dynamic `Value` keeps.
pub const NativeFormat = enum { msgpack, bson, toml };

/// Whether `T` is a type of one format's own items: `msgpack.Ext`, `bson.ObjectId` and their like.
pub fn isNativeItem(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zerde_native");
}

/// Whether `T` is a `Raw` of some format.
pub fn isRaw(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zerde_raw_format");
}

/// Whether `T` is a `Raw`, or an optional one: what an extras field may be.
pub fn isRawOrOptional(comptime T: type) bool {
    return isRaw(T) or (@typeInfo(T) == .optional and isRaw(@typeInfo(T).optional.child));
}

/// One step of a pull read: a scalar, or the start or end of an array or map. A map's events are
/// its keys and values alternately, so a key is the event before its value. A text or byte string
/// is valid until the next call.
pub const Event = union(enum) {
    null,
    bool: bool,
    integer: i128,
    float: f64,
    text: []const u8,
    bytes: []const u8,
    /// The element count when the format states it (a definite CBOR array), else null.
    array_begin: ?usize,
    array_end,
    /// The entry count when the format states it (a definite CBOR map), else null.
    map_begin: ?usize,
    map_end,
};

pub const ValueKind = enum {
    null,
    bool,
    number,
    string,
    bytes,
    array,
    object,
};

/// Numeric token returned by format backends before the typed layer casts it to `T`.
pub const Number = union(enum) {
    integer: i128,
    float: f64,
};

/// What a deserializer's `beginList` found: a list that has begun, with its length when the format states it, or a null, which
/// is taken and stands for an empty list. Its `beginMap` says the same of a map with a `bool`, false for a null.
pub const ListStart = union(enum) {
    none,
    items: ?usize,
};

/// What a deserializer's `readByteItem` found at a byte field: the byte string (the text of a format without byte strings), a
/// list that has begun, with its length when the format states it, or a null, which is taken.
pub const ByteItem = union(enum) {
    bytes: StringToken,
    list: ?usize,
    none,
};

pub const ObjectFieldLookup = union(enum) {
    end,
    field_index: usize,
    unknown,
};

/// String token that may either borrow input bytes or own a freshly allocated buffer.
pub const StringToken = struct {
    bytes: []const u8,
    allocated: bool,

    /// `memory` is what the token was read with: an `Allocator` or a `FixedPlace`.
    pub fn deinit(self: StringToken, memory: anytype) void {
        if (self.allocated) memory.free(@constCast(self.bytes));
    }
};

/// The memory of a byte string whose length the type states: a reader that builds one (from base64, escapes or chunks) measures it
/// and then allocates its exact length one time, and gets the bytes of the array here. So a fixed array is read without an
/// allocation, and one of another length is refused before anything is written.
pub const FixedPlace = struct {
    dest: []u8,

    pub const Error = error{LengthMismatch};

    pub fn alloc(self: FixedPlace, comptime T: type, len: usize) error{LengthMismatch}![]T {
        if (len != self.dest.len) return error.LengthMismatch;
        return self.dest;
    }

    pub fn dupe(self: FixedPlace, comptime T: type, bytes: []const T) error{LengthMismatch}![]T {
        const place = try self.alloc(T, bytes.len);
        @memcpy(place, bytes);
        return place;
    }

    pub fn free(_: FixedPlace, _: []u8) void {}
};

/// Frees a value that an owning read made, with the allocator of the read. A value of an aliased read must not come here: its
/// strings are the input's bytes. `zerdeFree` is called for every value of its type, a field's default value included.
pub fn free(allocator: Allocator, value: anytype) void {
    freeTyped(@TypeOf(value), allocator, value);
}

/// Entry point used by `root.zig` once a format module has been selected.
pub fn serialize(comptime Format: type, writer: *std.Io.Writer, value: anytype, comptime serde_cfg: anytype, comptime format_cfg: anytype) !void {
    comptime meta.checkConfig(@TypeOf(value), serde_cfg, .write);
    var serializer = Format.serializer(writer, format_cfg);
    comptime assertRoot(@TypeOf(serializer), @TypeOf(value), .write);
    defer if (@hasDecl(@TypeOf(serializer), "deinit")) serializer.deinit();
    try serializeValue(&serializer, value, serde_cfg, rootCarried(@TypeOf(serializer), @TypeOf(value), serde_cfg), Format, comptime fieldOrderPolicy(Format, format_cfg), NoResume{});
}

/// `serialize` with a serializer the caller made and keeps, for a format that has state to set up first (a gather write).
pub fn serializeInto(serializer: anytype, value: anytype, comptime serde_cfg: anytype, comptime Format: type, comptime format_cfg: anytype) !void {
    comptime meta.checkConfig(@TypeOf(value), serde_cfg, .write);
    comptime assertRoot(@TypeOf(serializer.*), @TypeOf(value), .write);
    try serializeValue(serializer, value, serde_cfg, rootCarried(@TypeOf(serializer.*), @TypeOf(value), serde_cfg), Format, comptime fieldOrderPolicy(Format, format_cfg), NoResume{});
}

/// `serializeInto` for a part of a value whose config is checked already: a format that writes some parts in another form does it with a
/// serializer of another type.
pub fn serializeWithin(serializer: anytype, value: anytype, comptime serde_cfg: anytype, comptime Format: type, comptime format_cfg: anytype) !void {
    try serializeValue(serializer, value, serde_cfg, rootCarried(@TypeOf(serializer.*), @TypeOf(value), serde_cfg), Format, comptime fieldOrderPolicy(Format, format_cfg), NoResume{});
}

/// The compile error of a root that is never a table, for a serializer or deserializer type `F` whose documents are one
/// (`root_is_table`). `direction` is `.read` or `.write`.
fn assertRoot(comptime F: type, comptime T: type, comptime direction: reflect.Hooks) void {
    if (@hasDecl(F, "root_is_table") and F.root_is_table and neverTable(T, direction, &.{})) {
        @compileError("the root of a TOML or BSON document is a table (write and read it as a field of a struct), and is never a " ++ @typeName(T));
    }
}

/// Whether the declared type alone says that no value of `T` is a table in `direction`. A type whose value decides is not one of
/// these: an optional of a table, a tagged union with a payload, and `Value`. A type with the hook of the direction is left to
/// the check of hooks. `seen` has the unions on the way to `T`; one that is met again is left to the walk, which says why no
/// pointer in an untagged union is followed.
fn neverTable(comptime T: type, comptime direction: reflect.Hooks, comptime seen: []const type) bool {
    if (hasHook(T, if (direction == .read) "zerdeDecode" else "zerdeEncode")) return false;
    if (meta.isPacked(T)) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum", .array => true,
        .optional => |info| neverTable(info.child, direction, seen),
        .pointer => |info| switch (info.size) {
            .slice => true,
            .one => neverTable(info.child, direction, seen),
            else => false,
        },
        // A tagged union with a payload is a map of one entry for that variant, and an untagged one is its payload, where a
        // struct by position takes an array alone.
        .@"union" => |info| info.tag_type != null and !contains(seen, T) and for (info.field_types) |Payload| {
            const table = Payload != void and
                (meta.unionRepr(T) != .untagged or !(isByPosition(Payload) or neverTable(Payload, direction, seen ++ .{T})));
            if (table) break false;
        } else true,
        // A struct by position is written as an array, and read from a map too.
        .@"struct" => T == Timestamp or T == Uuid or T == ByteString or isNativeItem(T) or (direction == .write and isByPosition(T)),
        else => false,
    };
}

fn contains(comptime types: []const type, comptime T: type) bool {
    for (types) |one| if (one == T) return true;
    return false;
}

fn isByPosition(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and !@typeInfo(T).@"struct".is_tuple and !meta.isPacked(T) and !isRaw(T) and !isSortedMap(T) and
        meta.structRepr(T) == .array;
}

/// The compile errors of what a struct, union or enum declares that a serializer or deserializer type `F` never holds: a name
/// that its format cannot spell, and, where it has no null (`has_no_null`), a member that takes nothing else. A name is UTF-8
/// in every format with names; `identifier_names` (ZON) takes none that is empty or holds a NUL byte, and `c_string_keys`
/// (BSON) no key with a NUL byte. `direction` is `.read` or `.write`.
fn assertDeclared(comptime F: type, comptime T: type, comptime cfg: anytype, comptime direction: reflect.Hooks) void {
    comptime {
        if (@hasDecl(F, "has_no_names")) return;
        @setEvalBranchQuota(100_000);
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                if (T == Timestamp or T == Uuid or T == ByteString or info.is_tuple or isNativeItem(T) or isRaw(T) or isSortedMap(T)) return;
                // A struct by position is written without its members' names, and a read takes it as an array too, so no
                // name of one is refused.
                const by_position = isByPosition(T);
                if (by_position and direction == .write) return;
                for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                    if (meta.isExtrasField(T, name)) continue;
                    switch (meta.effectiveFieldKey(T, name, cfg)) {
                        .text => |key| if (!by_position) assertName(F, T, key, true),
                        .integer => {},
                    }
                    // A read takes the default of an absent member.
                    if (@hasDecl(F, "has_no_null") and F.has_no_null and takesOnlyNull(FieldType, direction, &.{}) and (direction == .write or attrs.default_value_ptr == null)) {
                        @compileError("TOML has no null, and `" ++ name ++ "` takes nothing else: " ++ @typeName(T));
                    }
                }
            },
            .@"union" => |info| {
                if (info.tag_type == null or meta.unionRepr(T) == .untagged) return;
                for (info.field_names, info.field_types) |name, Payload| {
                    switch (meta.effectiveFieldKey(T, name, cfg)) {
                        // The name of a variant without a payload is a value, and of any other a key.
                        .text => |key| assertName(F, T, key, Payload != void),
                        .integer => {},
                    }
                }
            },
            .@"enum" => |info| {
                // A format that writes every enum as its number writes no tag name.
                if (meta.effectiveEnumRepr(T, cfg) == .integer or untagged.formOf(F).enums_are_numbers) return;
                for (info.field_names) |name| assertName(F, T, name, false);
            },
            else => {},
        }
    }
}

fn assertName(comptime F: type, comptime T: type, comptime name: []const u8, comptime is_key: bool) void {
    if (!std.unicode.utf8ValidateSlice(name)) @compileError("a name is not valid UTF-8, which this format refuses: " ++ @typeName(T));
    const has_nul = std.mem.indexOfScalar(u8, name, 0) != null;
    if (@hasDecl(F, "identifier_names") and (name.len == 0 or has_nul)) {
        @compileError("ZON has no name that is empty or holds a NUL byte: " ++ @typeName(T));
    }
    if (@hasDecl(F, "c_string_keys") and is_key and has_nul) @compileError("a BSON key cannot hold a NUL byte: " ++ @typeName(T));
}

/// Whether the declared type alone says that every value of `T` is written with a null in it, and that a read in
/// `direction` `.read` needs one. `seen` has the types on the way to `T`; one that is met again is left to the walk.
fn takesOnlyNull(comptime T: type, comptime direction: reflect.Hooks, comptime seen: []const type) bool {
    if (contains(seen, T)) return false;
    return switch (@typeInfo(T)) {
        .pointer => |info| info.size == .one and takesOnlyNull(info.child, direction, seen ++ .{T}),
        .array => |info| info.len != 0 and takesOnlyNull(info.child, direction, seen ++ .{T}),
        // An untagged union whose variants take nothing but null.
        .@"union" => |info| info.tag_type != null and meta.unionRepr(T) == .untagged and for (info.field_types) |Payload| {
            if (Payload != void and !takesOnlyNull(Payload, direction, seen ++ .{T})) break false;
        } else true,
        // Every item of a struct by position is written. A read takes a map too, where a default stands for an absent one.
        .@"struct" => |info| isByPosition(T) and for (info.field_types, info.field_attrs) |Field, attrs| {
            if ((direction == .write or attrs.default_value_ptr == null) and takesOnlyNull(Field, direction, seen ++ .{T})) break true;
        } else false,
        else => false,
    };
}

/// The compile error of a float wider than 64 bits in a format that holds none (`has_no_wide_floats`).
pub fn wideFloat(comptime T: type) noreturn {
    @compileError("CBOR, MessagePack, BSON and the binary format hold no float wider than 64 bits (convert it to f64, or keep it as text): " ++ @typeName(T));
}

/// The compile error of bytes that no choice reaches in a format that needs one.
pub fn missingBytes(comptime what: []const u8) noreturn {
    @compileError(what ++ " holds bytes, and this format has no byte type: choose how they are written with the serde option " ++
        "`bytes` (.string, .base64, .base64url or .list, or .uuid for a [16]u8) of the type or the call");
}

/// The choice of `bytes` of a value of type `T` that no struct or union holds, for a serializer or deserializer type `F`: the
/// call's, and null where `F` takes none or `T` holds no bytes.
fn rootChoice(comptime F: type, comptime T: type, comptime cfg: anytype) ?meta.BytesEncoding {
    comptime {
        if (!takesChoice(F, T)) return null;
        return meta.fittingBytes(meta.callBytes(cfg) orelse missingBytes("a " ++ @typeName(T)), T, "a " ++ @typeName(T));
    }
}

/// What a struct or union, or the call at the root, states for the values below it up to the next struct or union: it goes
/// through optionals, pointers, arrays, lists and sorted maps.
pub const Reach = struct {
    /// How byte strings are carried (`meta.BytesEncoding`), for a format that takes the choice.
    bytes: ?meta.BytesEncoding = null,
    /// An integer is carried as the text of its digits (`int_text`), for a format that takes the choice.
    int_text: bool = false,
    /// A null is not read as an empty list, `SortedMap` or `ByteString` (`deny_null_lists`).
    deny_null_lists: bool = false,
    /// A list of integers is not read as the bytes of a byte field (`deny_byte_lists`).
    deny_byte_lists: bool = false,
};

// A `Reach` has what a write and a read share, how values are carried (`rootCarried`, `memberCarried`), and what only a read
// looks at (`rootReach`, `memberReach`). A write leaves the latter at its default, so that a type is compiled one time for
// every read policy.

/// How the call carries the values of a `T` that no struct or union holds, for a serializer or deserializer type `F`.
fn rootCarried(comptime F: type, comptime T: type, comptime cfg: anytype) Reach {
    return .{ .bytes = rootChoice(F, T, cfg) };
}

/// The reach of a read by the call over a `T` that no struct or union holds.
fn rootReach(comptime F: type, comptime T: type, comptime cfg: anytype) Reach {
    var reach = rootCarried(F, T, cfg);
    reach.deny_null_lists = meta.callDenyNullLists(cfg);
    reach.deny_byte_lists = meta.callDenyByteLists(cfg);
    comptime assertNoListChoice(reach, "a " ++ @typeName(T));
    return reach;
}

/// The compile error of bytes that a read takes from a list alone, by their choice of `bytes`, and that may not come from one.
fn assertNoListChoice(comptime reach: Reach, comptime what: []const u8) void {
    if (reach.deny_byte_lists and reach.bytes == .list) {
        @compileError(what ++ " is read from a list alone (`bytes = .list`), which `deny_byte_lists` refuses");
    }
}

/// How the struct or union `T` carries its field or variant `name`, whose type is `Member`.
fn memberCarried(comptime F: type, comptime T: type, comptime name: []const u8, comptime Member: type, comptime cfg: anytype) Reach {
    comptime {
        var reach: Reach = .{};
        if (takesChoice(F, Member)) {
            const what = "`" ++ name ++ "` of " ++ @typeName(T);
            reach.bytes = meta.fittingBytes(meta.memberOption(.bytes, T, name, Member, cfg) orelse missingBytes(what), Member, what);
        }
        if (untagged.formOf(F).int_text_choice) reach.int_text = meta.memberIntText(T, name, Member, cfg);
        return reach;
    }
}

/// The reach of a read by the struct or union `T` over its field or variant `name`, whose type is `Member`.
fn memberReach(comptime F: type, comptime T: type, comptime name: []const u8, comptime Member: type, comptime cfg: anytype) Reach {
    var reach = memberCarried(F, T, name, Member, cfg);
    reach.deny_null_lists = meta.effectiveDenyNullLists(T, cfg);
    reach.deny_byte_lists = meta.effectiveDenyByteLists(T, cfg);
    comptime assertNoListChoice(reach, "`" ++ name ++ "` of " ++ @typeName(T));
    return reach;
}

fn takesChoice(comptime F: type, comptime T: type) bool {
    return untagged.formOf(F).bytes_choice and meta.optionDepth(.bytes, T, .{}) != null;
}

/// One step of a resumable write: `value` into the window `state.window` is the writer of, with `serializer` (which
/// is kept between steps, since the JSON one holds where it is). `error.WindowFull` says the window is full at a
/// token and the step is to be repeated with a fresh window, the same `value` and `state`; success says the value
/// is written.
pub fn serializeResumable(
    serializer: anytype,
    value: anytype,
    comptime serde_cfg: anytype,
    comptime Format: type,
    comptime format_cfg: anytype,
    state: *ResumeState,
) !void {
    comptime meta.checkConfig(@TypeOf(value), serde_cfg, .write);
    try serializeValue(serializer, value, serde_cfg, rootCarried(@TypeOf(serializer.*), @TypeOf(value), serde_cfg), Format, comptime fieldOrderPolicy(Format, format_cfg), state);
}

/// Copies what of `bytes[at.*..]` fits in the spare room of the fixed writer `w`, and says `error.WindowFull`
/// when that is not all of it.
pub fn copyPart(w: *std.Io.Writer, bytes: []const u8, at: *usize) error{WindowFull}!void {
    const room = w.buffer.len - w.end;
    const count = @min(room, bytes.len - at.*);
    @memcpy(w.buffer[w.end..][0..count], bytes[at.*..][0..count]);
    w.end += count;
    at.* += count;
    if (at.* < bytes.len) return error.WindowFull;
}

/// The format's field order for this write. A format declares `fieldOrderPolicy` when its config
/// can change the order, as deterministic CBOR does; every other format writes declaration order.
fn fieldOrderPolicy(comptime Format: type, comptime format_cfg: anytype) meta.FieldOrderPolicy {
    if (@hasDecl(Format, "fieldOrderPolicy")) return Format.fieldOrderPolicy(format_cfg);
    return .{};
}

/// Indexes of `T`'s fields in the order they are written.
pub fn structFieldOrder(
    comptime T: type,
    comptime Format: type,
    comptime info: std.builtin.Type.Struct,
    comptime cfg: anytype,
    comptime policy: meta.FieldOrderPolicy,
) [info.field_names.len]usize {
    const count = info.field_names.len;
    var order: [count]usize = undefined;
    for (0..count) |index| order[index] = index;
    // Bytes without names are read in declaration order.
    if (@hasDecl(Format, "has_no_names")) return order;
    const field_order = meta.effectiveFieldOrder(T, cfg, policy);
    if (field_order == .declaration) return order;

    // Resolve the sort keys once: the sort compares O(n^2) pairs, and resolving a key inside the
    // comparison exceeds the comptime branch quota on small structs.
    var sort_keys: [count][]const u8 = undefined;
    for (0..count) |index| {
        const key = meta.effectiveFieldKey(T, info.field_names[index], cfg);
        sort_keys[index] = switch (field_order) {
            .declaration => unreachable,
            .encoded_key => if (@hasDecl(Format, "encodeKey"))
                Format.encodeKey(key)
            else
                @compileError(@typeName(Format) ++ " does not define the encoded form of a key, so it cannot use field_order .encoded_key"),
            .length_first, .bytewise, .utf16 => switch (key) {
                .text => |name| name,
                .integer => @compileError(@typeName(T) ++ "." ++ info.field_names[index] ++ " has an integer key; use field_order .encoded_key or .declaration"),
            },
        };
    }

    // Insertion sort: stable, and field counts are small.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        var j = i;
        while (j > 0 and keyLess(field_order, sort_keys[order[j]], sort_keys[order[j - 1]])) : (j -= 1) {
            const swap = order[j - 1];
            order[j - 1] = order[j];
            order[j] = swap;
        }
    }
    return order;
}

fn keyLess(comptime field_order: meta.FieldOrder, a: []const u8, b: []const u8) bool {
    return switch (field_order) {
        .declaration => false,
        .length_first => if (a.len != b.len) a.len < b.len else std.mem.lessThan(u8, a, b),
        .bytewise, .encoded_key => std.mem.lessThan(u8, a, b),
        .utf16 => meta.utf16Order(a, b) == .lt,
    };
}

/// Entry point used by `root.zig` once a format-specific deserializer has been created.
pub fn deserialize(comptime T: type, allocator: Allocator, deserializer: anytype, comptime cfg: anytype) anyerror!T {
    comptime meta.checkConfig(T, cfg, .read);
    comptime assertRoot(@TypeOf(deserializer.*), T, .read);
    var result: T = undefined;
    try deserializeValue(TypedSink{}, T, &result, allocator, deserializer, cfg, rootReach(@TypeOf(deserializer.*), T, cfg), null, false, NoRead{});
    return result;
}

/// Reads one `T` and then ends the input with the deserializer's `finish`, when it has one: the value is released when that fails.
pub fn readWhole(comptime T: type, allocator: Allocator, deserializer: anytype, comptime cfg: anytype) anyerror!T {
    const value = try deserialize(T, allocator, deserializer, cfg);
    errdefer freeTypedPartial(T, allocator, value, borrowsStrings(deserializer));
    if (@hasDecl(@TypeOf(deserializer.*), "finish")) try deserializer.finish();
    return value;
}

/// `readWhole` that fills `diagnostic` when it fails.
pub fn readWholeWithDiagnostics(
    comptime T: type,
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostic: *diagnostic_mod.Diagnostic,
) anyerror!T {
    errdefer diagnostic.captureFromDeserializer(deserializer);
    const value = try deserializeWithDiagnostics(T, allocator, deserializer, cfg, diagnostic);
    errdefer freeTypedPartial(T, allocator, value, borrowsStrings(deserializer));
    if (@hasDecl(@TypeOf(deserializer.*), "finish")) try deserializer.finish();
    return value;
}

pub fn deserializeWithDiagnostics(
    comptime T: type,
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
) anyerror!T {
    comptime meta.checkConfig(T, cfg, .read);
    comptime assertRoot(@TypeOf(deserializer.*), T, .read);
    const reach = comptime rootReach(@TypeOf(deserializer.*), T, cfg);
    var result: T = undefined;
    const at = startOf(deserializer, true);
    deserializeValue(TypedSink{}, T, &result, allocator, deserializer, cfg, reach, diagnostics, true, NoRead{}) catch |err| {
        noteFailure(T, cfg, reach, .{}, deserializer, diagnostics.?, at, err);
        diagnostics.?.finishPath();
        return err;
    };
    return result;
}

/// Where a resumable write is. A write into a window that fills up stops at a token and keeps, for each open
/// container, how far it got, so the next call descends the same path and goes on: nothing is written twice and
/// nothing is sorted or buffered. The state is a few words per open container and lives in the caller's value.
pub const Level = struct {
    /// The container's opening token is written.
    entered: bool = false,
    /// A struct field's `beginStructField` result: whether its value follows.
    flag: bool = false,
    /// Where in the current item it is: 0 not started, 1 its value is being written.
    phase: u8 = 0,
    /// The items or fields that are complete.
    index: u32 = 0,
};

/// How far a long string, byte string or `Raw` is: bytes of the source written, and whether its head is.
pub const TextState = struct { at: usize = 0, started: bool = false };

/// The most containers a resumable write holds open at once.
pub const resume_max_depth = 128;

/// The most bytes any token of a resumable write takes, that a window must have room for (a number, a head, a
/// bracket, a float: at most 25 bytes of JSON for an `f64`, 41 for an `f128`, 9 of CBOR); a name adds its own, which
/// `keyRoom` counts.
pub const atomic_room = 64;

/// The room a window must have for a token of the integer type `T`: its digits, a sign and two quotes, and `atomic_room` at
/// least. A `comptime_int` has no width, and its value is known when the write is compiled.
pub fn integerRoom(comptime T: type) usize {
    if (T == comptime_int) return atomic_room;
    return @max(atomic_room, meta.decimalDigits(T) + 3);
}

/// Marks a write that is not resumable: every resume step compiles to nothing.
pub const NoResume = struct {};

/// The state of a resumable write; see `Level`. `window` is the writer the serializer writes into for this call.
pub const ResumeState = struct {
    levels: [resume_max_depth]Level = @splat(.{}),
    depth: usize = 0,
    window: ?*std.Io.Writer = null,
    leaf: TextState = .{},

    fn enter(self: *ResumeState) error{ResumeTooDeep}!*Level {
        if (self.depth == self.levels.len) return error.ResumeTooDeep;
        self.depth += 1;
        return &self.levels[self.depth - 1];
    }

    fn leave(self: *ResumeState) void {
        self.depth -= 1;
    }

    /// Stops at a token when the window has less than `n` bytes left.
    pub fn reserve(self: *const ResumeState, n: usize) error{WindowFull}!void {
        const w = self.window.?;
        if (w.buffer.len - w.end < n) return error.WindowFull;
    }
};

fn reserveRoom(rc: anytype, comptime n: usize) !void {
    if (comptime @TypeOf(rc) != NoResume) try rc.reserve(n);
}

/// The frame of the container being written: the state's own in a resumable write, else `local`, which goes with the call.
fn enterLevel(rc: anytype, local: *Level) error{ResumeTooDeep}!*Level {
    if (comptime @TypeOf(rc) == NoResume) return local;
    return rc.enter();
}

fn leaveLevel(rc: anytype) void {
    if (comptime @TypeOf(rc) != NoResume) rc.leave();
}

/// Opens a struct or a map of `count` members, which the format is told when it can use the number.
fn beginMembers(serializer: anytype, comptime T: type, count: usize) !void {
    if (@hasDecl(@TypeOf(serializer.*), "beginStructSized")) {
        try serializer.beginStructSized(T, count);
    } else {
        try serializer.beginStruct(T);
    }
}

/// Writes the start of a member named `name`, of a struct or of the one entry of a union: whether its value is to follow.
fn beginMember(serializer: anytype, comptime T: type, comptime name: []const u8, comptime Field: type, value: Field) !bool {
    if (@hasDecl(@TypeOf(serializer.*), "beginStructFieldValue")) return serializer.beginStructFieldValue(T, name, Field, value);
    return serializer.beginStructField(T, name, Field);
}

/// The format's own write of a whole list, array or union (`serializeWhole`), when it has one: whether it wrote the value.
fn writeWhole(serializer: anytype, comptime T: type, value: T, comptime cfg: anytype) !bool {
    if (comptime !@hasDecl(@TypeOf(serializer.*), "serializeWhole")) return false;
    return serializer.serializeWhole(T, value, cfg);
}

/// The room a struct field's or union variant's key can take on the wire: the escaped name, or a number.
fn keyRoom(comptime key: meta.FieldKey) usize {
    return atomic_room + switch (key) {
        .text => |name| 6 * name.len,
        .integer => 0,
    };
}

/// Whether `Child` is a `u8` array ending in a 0 sentinel: what a string literal points at. A pointer to one is text, in every
/// format and in both directions.
pub fn isTextLiteral(comptime Child: type) bool {
    return switch (@typeInfo(Child)) {
        .array => |array| array.child == u8 and if (array.sentinel()) |end| end == 0 else false,
        else => false,
    };
}

/// Writes a string, byte string or `Raw`: whole, or for a resumable write as far as the window goes, which is
/// `error.WindowFull` with `rc.leaf` saying where to go on.
fn emitText(serializer: anytype, rc: anytype, comptime kind: enum { string, bytes, bytes_inline, raw }, bytes: []const u8, comptime choice: ?meta.BytesEncoding) !void {
    const SerializerType = @TypeOf(serializer.*);
    if (comptime @TypeOf(rc) == NoResume) {
        switch (kind) {
            .string => try serializer.emitString(bytes),
            .bytes => try emitByteString(serializer, bytes, choice),
            .bytes_inline => if (@hasDecl(SerializerType, "emitBytesInline")) try serializer.emitBytesInline(bytes) else try emitByteString(serializer, bytes, choice),
            .raw => try serializer.emitRaw(bytes),
        }
        return;
    }
    const part = switch (kind) {
        .string => "emitStringPart",
        .bytes, .bytes_inline => if (@hasDecl(SerializerType, "emitBytesPart")) "emitBytesPart" else "emitStringPart",
        .raw => "emitRawPart",
    };
    if (comptime !@hasDecl(SerializerType, part)) @compileError("format " ++ @typeName(SerializerType) ++ " has no resumable " ++ part);
    if (comptime (kind == .bytes or kind == .bytes_inline) and untagged.formOf(SerializerType).bytes_choice) {
        try serializer.emitBytesPart(bytes, &rc.leaf, choice);
    } else {
        try @field(SerializerType, part)(serializer, bytes, &rc.leaf);
    }
    rc.leaf = .{};
}

/// A UUID as its text, whole in a window of any size: with its quotes it is below `atomic_room`.
fn emitUuidText(serializer: anytype, rc: anytype, value: Uuid) !void {
    try reserveRoom(rc, atomic_room);
    try serializer.emitString(&value.text());
}

/// An integer, as a number or, where the option `int_text` reaches it, as text.
fn emitInt(serializer: anytype, comptime reach: Reach, value: anytype) !void {
    if (comptime reach.int_text) return serializer.emitIntegerText(value);
    try serializer.emitInteger(value);
}

/// `serialize` into a window that may fill: with `rc` a `*ResumeState` it returns `error.WindowFull` at a token,
/// and a call with the same value and state goes on from there.
fn serializeValue(
    serializer: anytype,
    value: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    comptime Format: type,
    comptime order_policy: meta.FieldOrderPolicy,
    rc: anytype,
) anyerror!void {
    const T = @TypeOf(value);
    const SerializerType = @TypeOf(serializer.*);
    const resumable = comptime @TypeOf(rc) != NoResume;
    if (comptime hasHook(T, "zerdeEncode")) {
        if (comptime resumable) @compileError("a resumable write cannot call the encode hook of " ++ @typeName(T));
        if (!@hasDecl(SerializerType, "encoder")) {
            @compileError("format " ++ @typeName(SerializerType) ++ " cannot call the encode hook of " ++ @typeName(T));
        }
        // The choice that reaches the hook's type is what its encoder writes bytes with.
        var encoder = if (comptime untagged.formOf(SerializerType).bytes_choice)
            serializer.encoder(comptime meta.typeBytes(T, cfg))
        else
            serializer.encoder();
        try value.zerdeEncode(&encoder);
        try encoder.finish();
        return;
    }
    // A packed struct is its backing integer, as an enum is its number under `enum_repr = .integer`.
    if (comptime meta.isPacked(T)) {
        try reserveRoom(rc, integerRoom(meta.PackedInt(T)));
        try emitInt(serializer, reach, meta.packedToInt(T, value));
        return;
    }
    comptime assertDeclared(SerializerType, T, cfg, .write);
    switch (@typeInfo(T)) {
        .bool => {
            try reserveRoom(rc, atomic_room);
            try serializer.emitBool(value);
        },
        .int, .comptime_int => {
            try reserveRoom(rc, integerRoom(T));
            try emitInt(serializer, reach, value);
        },
        .float, .comptime_float => {
            try reserveRoom(rc, atomic_room);
            try serializer.emitFloat(value);
        },
        .optional => |info| {
            if (@typeInfo(info.child) == .optional) {
                @compileError("a nested optional is only supported as a struct field, where an absent field and null differ: " ++ @typeName(T));
            }
            untagged.assertOptionalChild(info.child);
            if (@hasDecl(SerializerType, "beginOptional")) {
                try reserveRoom(rc, atomic_room);
                if (value) |child| {
                    try serializer.beginOptional(true);
                    try serializeValue(serializer, child, cfg, reach, Format, order_policy, rc);
                } else {
                    try serializer.beginOptional(false);
                }
            } else {
                if (value) |child| {
                    try serializeValue(serializer, child, cfg, reach, Format, order_policy, rc);
                } else {
                    try reserveRoom(rc, atomic_room);
                    try serializer.emitNull();
                }
            }
        },
        .@"enum" => |info| {
            // A name, or the number.
            try reserveRoom(rc, @max(atomic_room + 6 * longestEnumName(info), integerRoom(info.tag_type)));
            if (comptime meta.effectiveEnumRepr(T, cfg) == .integer) {
                try emitInt(serializer, reach, @backingInt(value));
            } else if (isUnnamed(T, value)) {
                try serializer.emitInteger(@backingInt(value));
            } else if (@hasDecl(SerializerType, "emitEnum")) {
                try serializer.emitEnum(T, value);
            } else {
                try serializer.emitString(@tagName(value));
            }
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("a union without a tag type cannot be serialized: " ++ @typeName(T));
            comptime meta.checkUnionRepr(T);
            if (try writeWhole(serializer, T, value, cfg)) return;
            if (comptime meta.unionRepr(T) == .untagged) return serializeUntagged(serializer, value, cfg, Format, order_policy, rc);
            // Externally tagged: a variant without a payload is its key; any other is a map of one
            // entry, the key and the payload. A key is the variant's name, or an integer when the
            // variant has a `key` override. Both forms say which variant it is before its payload.
            switch (value) {
                inline else => |payload, tag| {
                    const key = comptime meta.effectiveFieldKey(T, @tagName(tag), cfg);
                    const Payload = @TypeOf(payload);
                    if (comptime @hasDecl(SerializerType, "has_no_names")) {
                        // A format without names writes the number of the tag, as of an enum, and then the payload.
                        try serializer.emitEnum(std.meta.Tag(T), tag);
                        if (Payload != void) try serializeValue(serializer, payload, cfg, .{}, Format, order_policy, rc);
                    } else if (comptime key == .integer and !@hasDecl(SerializerType, "supports_integer_keys")) {
                        @compileError("format " ++ @typeName(SerializerType) ++ " does not support integer keys: " ++ @typeName(T));
                    } else if (Payload == void) {
                        try reserveRoom(rc, keyRoom(key));
                        switch (comptime key) {
                            .text => |name| if (@hasDecl(SerializerType, "emitName")) try serializer.emitName(name) else try serializer.emitString(name),
                            .integer => |number| try serializer.emitInteger(number),
                        }
                    } else {
                        var local: Level = .{};
                        const level = try enterLevel(rc, &local);
                        defer leaveLevel(rc);
                        if (level.phase == 0) {
                            try reserveRoom(rc, keyRoom(key));
                            try beginMembers(serializer, T, 1);
                            level.flag = switch (comptime key) {
                                .text => |name| try beginMember(serializer, T, name, Payload, payload),
                                .integer => |number| try serializer.beginStructFieldInteger(T, number, Payload),
                            };
                            level.phase = 1;
                        }
                        if (level.phase == 1) {
                            if (level.flag) try serializeValue(serializer, payload, cfg, memberCarried(SerializerType, T, @tagName(tag), Payload, cfg), Format, order_policy, rc);
                            level.phase = 2;
                        }
                        try reserveRoom(rc, atomic_room);
                        try serializer.endStructField(T, @tagName(tag), Payload);
                        try serializer.endStruct(T);
                        level.* = .{};
                    }
                },
            }
        },
        .array => |info| {
            if (info.child == u8) {
                if (comptime reach.bytes == .uuid) return emitUuidText(serializer, rc, .{ .bytes = value[0..16].* });
                try emitText(serializer, rc, .bytes_inline, value[0..], reach.bytes);
                return;
            }

            if (try writeWhole(serializer, T, value, cfg)) return;

            try serializeItems(serializer, info.child, value[0..], cfg, reach, Format, order_policy, rc);
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (info.child == u8) {
                    try emitText(serializer, rc, .string, value, null);
                    return;
                }

                if (try writeWhole(serializer, T, value, cfg)) return;

                try serializeItems(serializer, info.child, value, cfg, reach, Format, order_policy, rc);
            },
            .one => {
                if (comptime isTextLiteral(info.child)) {
                    try emitText(serializer, rc, .string, value, null);
                    return;
                }
                try serializeValue(serializer, value.*, cfg, reach, Format, order_policy, rc);
            },
            else => @compileError("zerde cannot serialize pointer type " ++ @typeName(T)),
        },
        .@"struct" => |info| {
            if (T == Timestamp) {
                // Whole in a window of any size: its longest form, a tagged or quoted text, is well below `atomic_room`.
                try reserveRoom(rc, atomic_room);
                if (comptime @hasDecl(SerializerType, "emitTimestamp")) {
                    try serializer.emitTimestamp(value);
                } else {
                    var buffer: [Timestamp.max_text]u8 = undefined;
                    try serializer.emitString(try value.format(&buffer));
                }
                return;
            }
            if (T == Uuid) {
                if (comptime !@hasDecl(SerializerType, "emitUuid")) return emitUuidText(serializer, rc, value);
                try reserveRoom(rc, atomic_room);
                try serializer.emitUuid(value);
                return;
            }
            if (comptime isNativeItem(T)) {
                if (!@hasDecl(SerializerType, "native_format") or SerializerType.native_format != T.zerde_native) {
                    @compileError("format " ++ @typeName(SerializerType) ++ " cannot write a " ++ @typeName(T) ++ ", an item of " ++ @tagName(T.zerde_native));
                }
                try serializer.emitNative(value);
                return;
            }
            if (T == ByteString) {
                try emitText(serializer, rc, .bytes, value.bytes, reach.bytes);
                return;
            }
            if (comptime isRaw(T)) {
                if (!@hasDecl(SerializerType, "emitRaw") or SerializerType.raw_format != T.zerde_raw_format) {
                    @compileError("format " ++ @typeName(SerializerType) ++ " cannot write a " ++ @tagName(T.zerde_raw_format) ++ " Raw item");
                }
                try emitText(serializer, rc, .raw, value.bytes, null);
                return;
            }
            if (comptime isSortedMap(T)) {
                if (!@hasDecl(SerializerType, "beginMapEntry")) @compileError("format " ++ @typeName(SerializerType) ++ " cannot write a sorted map: " ++ @typeName(T));
                const sorted_maps: SortedMaps = if (@hasDecl(SerializerType, "sorted_maps")) SerializerType.sorted_maps else .stored;
                if (comptime sorted_maps == .refused) {
                    @compileError("a SortedMap is stored in length-first order and a canonical write streams, so it cannot sort " ++ @typeName(T) ++ ": write it with json.serializeCanonical");
                }
                var local: Level = .{};
                const level = try enterLevel(rc, &local);
                defer leaveLevel(rc);
                const order: []usize = if (comptime sorted_maps == .indexed) try serializer.sortedOrder(value.entries) else &.{};
                defer if (comptime sorted_maps == .indexed) serializer.freeSortedOrder(order);
                // The entries are written as they are, in order, and refused if they are not: what goes out is in key order.
                if (!level.entered) {
                    try reserveRoom(rc, atomic_room);
                    try beginMembers(serializer, T, value.entries.len);
                    level.entered = true;
                }
                // An entry is its key (a text, which a window may end inside), its value, and the tokens around them: `phase` is the
                // part it is in, 0 for the start, 1 the key, 2 after the key, 3 the value, and `index` the entries done.
                var index: usize = level.index;
                while (index < value.entries.len) : (index += 1) {
                    const entry = value.entries[if (comptime sorted_maps == .indexed) order[index] else index];
                    if (level.phase == 0) {
                        if (comptime sorted_maps == .stored) {
                            if (index > 0) try sorted.checkNext(value.entries[index - 1].key, entry.key);
                        }
                        try reserveRoom(rc, atomic_room);
                        try serializer.beginMapEntry();
                        level.phase = 1;
                    }
                    if (level.phase == 1) {
                        try emitText(serializer, rc, .string, entry.key, null);
                        level.phase = 2;
                    }
                    if (level.phase == 2) {
                        try reserveRoom(rc, atomic_room);
                        try serializer.endMapKey();
                        level.phase = 3;
                    }
                    if (level.phase == 3) {
                        try serializeValue(serializer, entry.value, cfg, reach, Format, order_policy, rc);
                        level.phase = 4;
                    }
                    try reserveRoom(rc, atomic_room);
                    try serializer.endStructField(T, "entry", @TypeOf(entry.value));
                    level.phase = 0;
                    level.index = @intCast(index + 1);
                }
                try reserveRoom(rc, atomic_room);
                try serializer.endStruct(T);
                level.* = .{};
                return;
            }
            if (info.is_tuple) @compileError("tuple structs are not supported: " ++ @typeName(T));
            // A format without names writes every struct by position already, as its walk below does.
            if (comptime meta.structRepr(T) == .array and !@hasDecl(SerializerType, "has_no_names")) {
                if (try writeWhole(serializer, T, value, cfg)) return;
                try serializeByPosition(serializer, value, cfg, Format, order_policy, rc);
                return;
            }
            if (comptime meta.effectiveDeclaredInOrder(T, cfg) and @hasDecl(Format, "encodeKey")) assertDeclaredOrder(T, cfg, Format.encodeKey);

            // The extras field is not a member: its entries are members of this struct's map.
            const extras_name = comptime meta.extrasField(T);
            if (comptime extras_name != null and !@hasDecl(SerializerType, "beginExtras")) {
                @compileError("format " ++ @typeName(SerializerType) ++ " cannot write extras: " ++ @typeName(T));
            }
            if (comptime resumable and extras_name != null) @compileError("a resumable write cannot write extras: " ++ @typeName(T));
            const extras_bytes: []const u8 = if (comptime extras_name) |name| extrasBytes(@field(value, name)) else &.{};

            // In key order the extras are merged among the declared members; otherwise they follow them.
            const extras_order = comptime meta.effectiveFieldOrder(T, cfg, order_policy);
            const merge_extras = comptime extras_name != null and (extras_order == .encoded_key or extras_order == .utf16);

            var local: Level = .{};
            const level = try enterLevel(rc, &local);
            defer leaveLevel(rc);

            // TOML uses two passes so scalars appear before nested tables; JSON stays at one pass.
            const pass_count = comptime SerializerType.structPassCount(T);
            if (!level.entered) {
                try reserveRoom(rc, atomic_room);
                if (@hasDecl(SerializerType, "beginStructSized")) {
                    var field_count: usize = if (comptime extras_name != null) try serializer.extrasCount(extras_bytes, merge_extras) else 0;
                    inline for (0..pass_count) |pass| {
                        inline for (info.field_names, info.field_types, info.field_attrs) |field_name, field_type, field_attrs| {
                            if (field_attrs.@"comptime") {
                                @compileError("comptime struct fields are not supported: " ++ @typeName(T) ++ "." ++ field_name);
                            }

                            if (comptime meta.isExtrasField(T, field_name)) continue;
                            if (SerializerType.includeStructField(T, field_type, pass)) {
                                if (!omitField(SerializerType, T, field_name, field_type, cfg, @field(value, field_name))) field_count += 1;
                            }
                        }
                    }
                    try serializer.beginStructSized(T, field_count);
                } else {
                    try serializer.beginStruct(T);
                }
                level.entered = true;
            }
            const field_order = comptime structFieldOrder(T, Format, info, cfg, order_policy);
            var extras = if (comptime extras_name != null) try serializer.beginExtras(extras_bytes) else {};
            // The fields written so far, counted over the unrolled loops, which is where a resumed write skips to.
            var written: u32 = 0;
            inline for (0..pass_count) |pass| {
                inline for (field_order) |field_index| {
                    const field_name = info.field_names[field_index];
                    const field_type = info.field_types[field_index];
                    if (info.field_attrs[field_index].@"comptime") {
                        @compileError("comptime struct fields are not supported: " ++ @typeName(T) ++ "." ++ field_name);
                    }

                    if (comptime meta.isExtrasField(T, field_name)) continue;
                    if (SerializerType.includeStructField(T, field_type, pass)) {
                        const field_value = @field(value, field_name);
                        // Omission is decided by the typed layer so formats do not duplicate that policy.
                        const omitted = omitField(SerializerType, T, field_name, field_type, cfg, field_value);
                        // The key is what a format with names writes; without them only the member's place counts.
                        const key: meta.FieldKey = comptime if (@hasDecl(SerializerType, "has_no_names"))
                            .{ .text = field_name }
                        else
                            meta.effectiveFieldKey(T, field_name, cfg);
                        // Also before an omitted member: an extra may not stand in for it.
                        if (comptime merge_extras) {
                            if (comptime extras_order == .utf16) {
                                try serializer.emitExtrasBeforeName(&extras, comptime key.text);
                            } else {
                                try serializer.emitExtrasBefore(&extras, comptime Format.encodeKey(key));
                            }
                        }
                        if (!omitted) {
                            const mine = written;
                            written += 1;
                            if (!resumable or mine >= level.index) {
                                if (level.phase == 0) {
                                    try reserveRoom(rc, keyRoom(key));
                                    level.flag = switch (comptime key) {
                                        .text => |emitted_name| try beginMember(serializer, T, emitted_name, field_type, field_value),
                                        .integer => |emitted_key| if (@hasDecl(SerializerType, "supports_integer_keys"))
                                            try serializer.beginStructFieldInteger(T, emitted_key, field_type)
                                        else
                                            @compileError("format " ++ @typeName(SerializerType) ++ " does not support integer keys: " ++ @typeName(T) ++ "." ++ field_name),
                                    };
                                    level.phase = 1;
                                }
                                if (level.phase == 1) {
                                    if (level.flag) {
                                        const field_reach = comptime memberCarried(SerializerType, T, field_name, field_type, cfg);
                                        // A nested optional field is written as its inner optional, where null is a value. A format
                                        // with names has omitted the outer null above; one without them marks the outer optional.
                                        if (comptime isNestedOptional(field_type)) {
                                            if (comptime @hasDecl(SerializerType, "has_no_names")) {
                                                try serializer.beginOptional(field_value != null);
                                                if (field_value) |inner| try serializeValue(serializer, inner, cfg, field_reach, Format, order_policy, rc);
                                            } else try serializeValue(serializer, field_value.?, cfg, field_reach, Format, order_policy, rc);
                                        } else {
                                            try serializeValue(serializer, field_value, cfg, field_reach, Format, order_policy, rc);
                                        }
                                    }
                                    level.phase = 2;
                                }
                                try reserveRoom(rc, atomic_room);
                                switch (comptime key) {
                                    .text => |emitted_name| try serializer.endStructField(T, emitted_name, field_type),
                                    .integer => try serializer.endStructField(T, field_name, field_type),
                                }
                                level.phase = 0;
                                level.index = mine + 1;
                            }
                        }
                    }
                }
            }
            try reserveRoom(rc, atomic_room);
            if (comptime extras_name != null) try serializer.finishExtras(&extras, comptime declaredKeys(T, info, cfg));
            try serializer.endStruct(T);
            level.* = .{};
        },
        else => @compileError("zerde cannot serialize " ++ @typeName(T)),
    }
}

/// The `f64` a format without a wider float writes a `comptime_float` as. One that `f64` rounds to infinity, or to zero, is
/// another number, so it is refused when compiled.
pub fn comptimeF64(comptime value: comptime_float) f64 {
    const narrowed: f64 = value;
    if (std.math.isInf(narrowed) or (narrowed == 0 and value != 0)) @compileError("this number has no `f64`; give it a float type that holds it");
    return narrowed;
}

/// Whether `value` is one of the values a non-exhaustive enum has no name for, which every format writes as its number.
pub fn isUnnamed(comptime T: type, value: T) bool {
    if (comptime @typeInfo(T).@"enum".mode == .exhaustive) return false;
    return std.enums.tagName(T, value) == null;
}

/// An untagged union (`untagged.zig`): the payload alone, which is null for a variant without one. A float goes out as a float
/// token where the format could write it as an integer (`emitFloatAsFloat`). It enters no `Level`: the variant is a function
/// of `value`, and the payload's own levels carry what a resumable write has done.
fn serializeUntagged(
    serializer: anytype,
    value: anytype,
    comptime cfg: anytype,
    comptime Format: type,
    comptime order_policy: meta.FieldOrderPolicy,
    rc: anytype,
) anyerror!void {
    const T = @TypeOf(value);
    const SerializerType = @TypeOf(serializer.*);
    comptime {
        assertUntaggedReadable(SerializerType, T);
        _ = untagged.plan(T, cfg, untagged.formOf(SerializerType));
    }
    switch (value) {
        inline else => |payload, tag| {
            const Payload = @TypeOf(payload);
            if (Payload == void) {
                try reserveRoom(rc, atomic_room);
                try serializer.emitNull();
            } else if (comptime @typeInfo(Payload) == .float and @hasDecl(SerializerType, "emitFloatAsFloat")) {
                try reserveRoom(rc, atomic_room);
                try serializer.emitFloatAsFloat(payload);
            } else {
                try serializeValue(serializer, payload, cfg, memberCarried(SerializerType, T, @tagName(tag), Payload, cfg), Format, order_policy, rc);
            }
        },
    }
}

/// A compile error for an untagged union in a format whose input states no kind of value.
fn assertUntaggedReadable(comptime F: type, comptime T: type) void {
    if (@hasDecl(F, "has_no_names")) @compileError("an untagged union goes by the kind of a value, which this format does not state: " ++ @typeName(T));
}

/// The items of an array or slice, as an array of `Child`, going on from the item a resumable write stopped in.
fn serializeItems(
    serializer: anytype,
    comptime Child: type,
    items: []const Child,
    comptime cfg: anytype,
    comptime reach: Reach,
    comptime Format: type,
    comptime order_policy: meta.FieldOrderPolicy,
    rc: anytype,
) anyerror!void {
    var local: Level = .{};
    const level = try enterLevel(rc, &local);
    defer leaveLevel(rc);
    if (!level.entered) {
        try reserveRoom(rc, atomic_room);
        try serializer.beginArray(Child, items.len);
        level.entered = true;
    }
    var index: usize = level.index;
    while (index < items.len) : (index += 1) {
        if (level.phase == 0) {
            try reserveRoom(rc, atomic_room);
            try serializer.beginArrayItem(Child, index);
            level.phase = 1;
        }
        if (level.phase == 1) {
            try serializeValue(serializer, items[index], cfg, reach, Format, order_policy, rc);
            level.phase = 2;
        }
        try reserveRoom(rc, atomic_room);
        try serializer.endArrayItem(Child, index);
        level.phase = 0;
        level.index = @intCast(index + 1);
    }
    try reserveRoom(rc, atomic_room);
    try serializer.endArray(Child, items.len);
    level.* = .{};
}

/// A struct by position: an array of its fields in declaration order, going on from the field a resumable write stopped in.
fn serializeByPosition(
    serializer: anytype,
    value: anytype,
    comptime cfg: anytype,
    comptime Format: type,
    comptime order_policy: meta.FieldOrderPolicy,
    rc: anytype,
) anyerror!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T).@"struct";
    const resumable = comptime @TypeOf(rc) != NoResume;
    var local: Level = .{};
    const level = try enterLevel(rc, &local);
    defer leaveLevel(rc);
    // The items have a type each, so the array as a whole states none.
    if (!level.entered) {
        try reserveRoom(rc, atomic_room);
        try serializer.beginArray(void, info.field_names.len);
        level.entered = true;
    }
    inline for (info.field_names, info.field_types, 0..) |name, FieldType, index| {
        if (!resumable or index >= level.index) {
            if (level.phase == 0) {
                try reserveRoom(rc, atomic_room);
                try serializer.beginArrayItem(FieldType, index);
                level.phase = 1;
            }
            if (level.phase == 1) {
                const field_reach = comptime memberCarried(@TypeOf(serializer.*), T, name, FieldType, cfg);
                try serializeValue(serializer, @field(value, name), cfg, field_reach, Format, order_policy, rc);
                level.phase = 2;
            }
            try reserveRoom(rc, atomic_room);
            try serializer.endArrayItem(FieldType, index);
            level.phase = 0;
            level.index = @intCast(index + 1);
        }
    }
    try reserveRoom(rc, atomic_room);
    try serializer.endArray(void, info.field_names.len);
    level.* = .{};
}

/// The first field of `T` that is not after the one before it in the order of the encoded keys `encode` gives (`null` when
/// all are), with that one: a repeated key is not after it either.
pub fn declaredOrderFault(comptime T: type, comptime cfg: anytype, comptime encode: anytype) ?struct { field: []const u8, previous: []const u8 } {
    comptime {
        @setEvalBranchQuota(100_000);
        const info = @typeInfo(T).@"struct";
        var previous: ?[]const u8 = null;
        var previous_name: []const u8 = "";
        for (info.field_names) |name| {
            const key = encode(meta.effectiveFieldKey(T, name, cfg));
            if (previous) |before| {
                if (!std.mem.lessThan(u8, before, key)) return .{ .field = name, .previous = previous_name };
            }
            previous = key;
            previous_name = name;
        }
        return null;
    }
}

/// A struct that declares `declared_in_order` has its fields in the ascending order of their encoded keys, `encode` being the
/// format's `encodeKey`: a compile error names the first field that is not after the one before it. A type with extras has
/// members that are not fields, so it cannot be in order.
pub fn assertDeclaredOrder(comptime T: type, comptime cfg: anytype, comptime encode: anytype) void {
    comptime {
        if (meta.extrasField(T) != null) @compileError("a type with extras cannot declare its fields in order: " ++ @typeName(T));
        if (declaredOrderFault(T, cfg, encode)) |fault| {
            @compileError(@typeName(T) ++ " declares its fields in order, but `" ++ fault.field ++ "` is not after `" ++ fault.previous ++
                "` in the order of their encoded keys");
        }
    }
}

/// The bytes of an extras field, which is `Raw` or `?Raw`; none for a null.
pub fn extrasBytes(extras: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(extras))) {
        .optional => if (extras) |raw| raw.bytes else &.{},
        else => extras.bytes,
    };
}

/// The wire keys of every declared member, which an extras entry must not repeat.
pub fn declaredKeys(comptime T: type, comptime info: std.builtin.Type.Struct, comptime cfg: anytype) []const meta.FieldKey {
    comptime {
        var keys: [info.field_names.len]meta.FieldKey = undefined;
        var count: usize = 0;
        for (info.field_names) |field_name| {
            if (meta.isExtrasField(T, field_name)) continue;
            keys[count] = meta.effectiveFieldKey(T, field_name, cfg);
            count += 1;
        }
        const final = keys[0..count].*;
        return &final;
    }
}

/// Whether a user type declares the wire hook `name`: `zerdeDecode`, `zerdeEncode` or `zerdeFree`.
pub fn hasHook(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

/// Bytes go to the format's byte-string token; a format with none carries them as `choice` says, where it takes one, and as a
/// string otherwise.
fn emitByteString(serializer: anytype, bytes: []const u8, comptime choice: ?meta.BytesEncoding) !void {
    if (comptime untagged.formOf(@TypeOf(serializer.*)).bytes_choice) {
        try serializer.emitBytes(bytes, choice);
    } else if (@hasDecl(@TypeOf(serializer.*), "emitBytes")) {
        try serializer.emitBytes(bytes);
    } else {
        try serializer.emitString(bytes);
    }
}

pub fn isNestedOptional(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |info| @typeInfo(info.child) == .optional,
        else => false,
    };
}

/// Whether a struct field is left out of the output. The field's `optional` policy decides for a
/// plain optional; a nested optional (`??T`) is absent when its outer optional is null. A format without names leaves none
/// out: its reader could not tell which.
fn omitField(comptime SerializerType: type, comptime T: type, comptime field_name: []const u8, comptime FieldType: type, comptime cfg: anytype, value: FieldType) bool {
    if (@typeInfo(FieldType) != .optional or @hasDecl(SerializerType, "has_no_names")) return false;
    if (comptime isNestedOptional(FieldType)) return value == null;
    return switch (comptime meta.effectiveOptionalPolicy(T, field_name, cfg)) {
        .lenient => meta.effectiveOmitNullFields(T, cfg) and value == null,
        .nullable => false,
        .absent => value == null,
    };
}

/// What the typed walk builds, as a sink says: `TypedSink` builds the Zig value of `T`; `wire.WireSink`
/// builds its fixed layout (`wire.Wire(T)`) straight from the reader. Every rule of a read (what a token
/// may be, bounds, field keys, optionals, unions, defaults, unknown and repeated fields, `check`) is in this
/// one walk, and a sink says only how a result is assembled, so a layout has no second copy of a rule.
/// The walk is destination-passing: a value is read into the `*Of(T)` the caller gives, so what a container has
/// built so far is in the destination and not in a frame of the walk, which is what lets a resumable read
/// (`ReadLevel`) stop in the middle of one. A sink has `Of(T)`, the type of the result for `T`, and `scalar`,
/// `timestamp`, `text`, `textOf`, `literal`, `bytesOf`, `list`, `someDest`, `none`, `enumOf`, `unionDest`, `unionVoid`, `fromDefault`, `fresh`, `check` and
/// `free`, as `TypedSink` shows. `fresh` is called on the new destinations of a read (the root, the items of a list or a sorted
/// map) before anything is read into them, so a layout that leaves this process can zero its padding there.
pub const TypedSink = struct {
    pub fn Of(comptime T: type) type {
        return T;
    }

    pub fn scalar(_: TypedSink, comptime T: type, value: T) !T {
        return value;
    }

    /// A time, put into the destination: a layout with padding writes its fields, so that the padding keeps what `fresh` put there.
    pub fn timestamp(_: TypedSink, dest: *Timestamp, value: Timestamp) !void {
        dest.* = value;
    }

    /// A string field, `bytes` being the input's own bytes, the reader's rewritten ones, or a copy.
    pub fn text(_: TypedSink, comptime T: type, bytes: []const u8) !T {
        return if (@typeInfo(T).pointer.attrs.@"const") bytes else @constCast(bytes);
    }

    /// The text a `text` result holds.
    pub fn textOf(_: TypedSink, text_value: []const u8) []const u8 {
        return text_value;
    }

    /// The pointer to a literal's array (`isTextLiteral`), made from the `text` that was read as a slice of its length is; the
    /// text is freed unless it is `borrowed`, the input's own.
    pub fn literal(_: TypedSink, comptime T: type, allocator: Allocator, text_value: []const u8, borrowed: bool) !T {
        defer if (!borrowed) allocator.free(text_value);
        const Array = @typeInfo(T).pointer.child;
        const array = try allocator.create(Array);
        @memcpy(array[0..], text_value);
        setSentinel(Array, array);
        return array;
    }

    /// A `ByteString` or a `Raw` that holds `bytes`.
    pub fn bytesOf(_: TypedSink, comptime T: type, bytes: []const u8) !T {
        return .{ .bytes = bytes };
    }

    /// A string left in the stream, which is where its bytes are: only a layout of offsets (`wire.WireSink`) can say it.
    pub fn span(_: TypedSink, comptime T: type, _: u64, _: usize) !T {
        @compileError("a Zig value cannot hold a string that is left in the stream: " ++ @typeName(T));
    }

    pub fn list(_: TypedSink, comptime T: type, items: []@typeInfo(T).pointer.child) !T {
        return items;
    }

    /// Makes `dest` the present optional and gives its value to read into; with `init` false it is present already
    /// (a resumable read coming back to a value it began).
    pub fn someDest(_: TypedSink, comptime T: type, dest: *T, init: bool) *@typeInfo(T).optional.child {
        if (init) dest.* = placeholder(@typeInfo(T).optional.child);
        return &dest.*.?;
    }

    pub fn none(_: TypedSink, comptime T: type, dest: *T) !void {
        dest.* = null;
    }

    pub fn enumOf(_: TypedSink, comptime T: type, value: T) !T {
        return value;
    }

    /// Makes `dest` the variant `name` and gives its payload to read into; with `init` false it is that variant
    /// already.
    pub fn unionDest(_: TypedSink, comptime T: type, comptime name: []const u8, dest: *T, init: bool) *@FieldType(T, name) {
        if (init) dest.* = @unionInit(T, name, undefined);
        return &@field(dest.*, name);
    }

    pub fn unionVoid(_: TypedSink, comptime T: type, comptime name: []const u8, dest: *T) !void {
        dest.* = @unionInit(T, name, {});
    }

    /// The value of a field the input did not name: a copy of its declared default, so that `free` can release it as it
    /// releases what was read. An aliased read copies it too.
    pub fn fromDefault(_: TypedSink, comptime T: type, allocator: Allocator, value: T, dest: *T) !void {
        dest.* = try copyDefault(T, allocator, value);
    }

    /// Nothing reads a Zig value's padding, so a new destination is left as it is.
    pub fn fresh(_: anytype) void {}

    /// A type's own `check` runs once the struct is built, for rules across fields. Its error is
    /// returned as it is; the fields already read are released.
    pub fn check(_: TypedSink, comptime T: type, _: Allocator, result: *const T) anyerror!void {
        if (comptime @hasDecl(T, "check")) try result.check();
    }

    pub fn free(_: TypedSink, comptime T: type, allocator: Allocator, value: T, borrowed_strings: bool) void {
        freeTypedPartial(T, allocator, value, borrowed_strings);
    }
};

/// A value that makes an optional of `Child` present before its payload is read. The payload is undefined, but an assignment of
/// a plain `undefined` would leave the presence undefined too, and a pointer payload, whose null is the absence, needs an address.
fn placeholder(comptime Child: type) Child {
    if (comptime @typeInfo(Child) == .pointer) {
        const info = @typeInfo(Child).pointer;
        if (info.size == .slice) return @as([*]info.child, @ptrFromInt(@max(1, @alignOf(info.child))))[0..0];
        return @ptrFromInt(@max(1, @alignOf(info.child)));
    }
    var payload: Child = undefined;
    _ = &payload;
    return payload;
}

/// `value`, a declared default in static memory, with every slice and pointer in it copied into `allocator`: what
/// `freeTypedPartial` releases. A type with a hook owns its memory in its own way, so it is returned as it is.
fn copyDefault(comptime T: type, allocator: Allocator, value: T) Allocator.Error!T {
    if (comptime hasHook(T, "zerdeFree") or hasHook(T, "zerdeDecode") or hasHook(T, "zerdeEncode") or meta.isPacked(T)) return value;
    switch (@typeInfo(T)) {
        .optional => |info| {
            const child = value orelse return null;
            return try copyDefault(info.child, allocator, child);
        },
        .array => |info| {
            if (info.child == u8) return value;
            var result = value;
            var done: usize = 0;
            errdefer for (result[0..done]) |item| freeTypedPartial(info.child, allocator, item, false);
            while (done < info.len) : (done += 1) result[done] = try copyDefault(info.child, allocator, value[done]);
            return result;
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                const items = try allocator.dupe(info.child, value);
                if (info.child == u8) return items;
                errdefer allocator.free(items);
                var done: usize = 0;
                errdefer for (items[0..done]) |item| freeTypedPartial(info.child, allocator, item, false);
                while (done < items.len) : (done += 1) items[done] = try copyDefault(info.child, allocator, value[done]);
                return items;
            },
            .one => {
                const ptr = try allocator.create(info.child);
                errdefer allocator.destroy(ptr);
                ptr.* = try copyDefault(info.child, allocator, value.*);
                return ptr;
            },
            else => return value,
        },
        .@"struct" => |info| {
            var result = value;
            var done: usize = 0;
            errdefer inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!attrs.@"comptime" and i < done) freeTypedPartial(FieldType, allocator, @field(result, name), false);
            };
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!attrs.@"comptime") @field(result, name) = try copyDefault(FieldType, allocator, @field(value, name));
                done = i + 1;
            }
            return result;
        },
        .@"union" => |info| {
            if (info.tag_type == null) return value;
            switch (value) {
                inline else => |payload, tag| return @unionInit(T, @tagName(tag), try copyDefault(@TypeOf(payload), allocator, payload)),
            }
        },
        else => return value,
    }
}

/// Reads one `T` as `sink` builds it: the typed walk, for a sink of another layout (see `TypedSink`).
pub fn deserializeInto(sink: anytype, comptime T: type, allocator: Allocator, deserializer: anytype, comptime cfg: anytype) anyerror!@TypeOf(sink).Of(T) {
    comptime meta.checkConfig(T, cfg, .read);
    comptime assertRoot(@TypeOf(deserializer.*), T, .read);
    var result: @TypeOf(sink).Of(T) = undefined;
    @TypeOf(sink).fresh(@as(*[1]@TypeOf(sink).Of(T), &result));
    try deserializeValue(sink, T, &result, allocator, deserializer, cfg, rootReach(@TypeOf(deserializer.*), T, cfg), null, false, NoRead{});
    return result;
}

/// One step of a resumable read into `dest`: `deserializer` is a chunk reader (`chunk.Reader`) and `rc` the state
/// (`typed_resume.State`). `error.NeedMore` says the chunk is used up and the step is to be made again, with the
/// same `dest` and `rc`, once the reader has the next chunk; success says `dest` holds the value. After any other
/// error `dest` and `rc` are not to be used again, and nothing is freed: a resumable read takes its memory from an
/// arena or a fixed buffer.
pub fn deserializeResumable(
    sink: anytype,
    comptime T: type,
    dest: *@TypeOf(sink).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    rc: anytype,
) anyerror!void {
    comptime meta.checkConfig(T, cfg, .read);
    try deserializeValue(sink, T, dest, allocator, deserializer, cfg, rootReach(@TypeOf(deserializer.*), T, cfg), null, false, rc);
}

/// Marks a read that is not resumable: every resume step compiles to nothing.
pub const NoRead = struct {};

/// The frame of the optional, union or field value being read: the state's own in a resumable read, else `local`, which goes with the call.
fn enterRead(rc: anytype, local: *ReadLevel) *ReadLevel {
    if (comptime @TypeOf(rc) == NoRead) return local;
    return rc.enter();
}

fn leaveRead(rc: anytype) void {
    if (comptime @TypeOf(rc) != NoRead) rc.leave();
}

/// What a resumable read keeps for one open container, optional or union between calls. The walk goes down the same
/// path again at each call, and each level skips what it has done and goes on from here; what the numbers mean is
/// said where each is used (`typed_resume.zig`).
pub const ReadLevel = struct {
    phase: u8 = 0,
    /// Items or entries complete.
    index: usize = 0,
    /// Items or entries the container states.
    count: usize = 0,
    /// A list or a sorted map: the items `items` has room for, up to `count`.
    cap: usize = 0,
    /// A struct: the fields before this rank have a value, read or resolved as absent.
    cursor: usize = 0,
    /// A struct's field rank or a union's variant, from the key just read.
    pick: usize = 0,
    /// A list or a sorted map: the array of its items, in the sink's element type.
    items: ?*anyopaque = null,
    /// A sorted map: the key of the entry before.
    prev: []const u8 = &.{},
    /// A struct: a required field has no key, which is said at the end.
    missing: bool = false,
};

/// The string, key or `Raw` a resumable read is in the middle of: its length, how much of it has come, and where
/// it goes. Only one is in flight at a time, so a read has one.
pub const ReadLeaf = struct {
    started: bool = false,
    len: usize = 0,
    at: usize = 0,
    buf: []u8 = &.{},
    /// A string left in the stream (`typed_resume.textInto`): where its bytes begin in the stream.
    start: u64 = 0,
    /// A text that is dropped, not kept (a key longer than every name), is still checked as UTF-8, a piece at a time.
    utf8: bulk.Utf8Stream = .{},
};

pub fn deserializeValue(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    if (comptime hasHook(T, "zerdeDecode")) {
        if (comptime @TypeOf(rc) != NoRead) @compileError("a resumable read cannot call the decode hook of " ++ @typeName(T));
        if (!@hasDecl(DeserializerType, "pullView")) {
            @compileError("format " ++ @typeName(DeserializerType) ++ " cannot call the decode hook of " ++ @typeName(T));
        }
        var reader = deserializer.pullView(allocator);
        defer reader.deinit();
        const decoded = try T.zerdeDecode(allocator, &reader);
        // The hook reads one whole item, no less; what it built is released before the error.
        if (!reader.done) {
            freeTypedPartial(T, allocator, decoded, borrowsStrings(deserializer));
            return error.HookIncomplete;
        }
        dest.* = decoded;
        return;
    }
    // A packed struct is read as its backing integer (the integer arm below, with its range check), and refused where the
    // bits name a value the type does not define; its own `check` then runs, as a struct's does.
    if (comptime meta.isPacked(T)) {
        dest.* = try s.scalar(T, try meta.packedFromInt(T, try readIntCarried(meta.PackedInt(T), reach, deserializer)));
        try s.check(T, allocator, dest);
        return;
    }
    comptime assertDeclared(DeserializerType, T, cfg, .read);
    switch (@typeInfo(T)) {
        .bool => dest.* = try s.scalar(T, try deserializer.readBool()),
        // Formats parse numbers once into a common token; the typed layer is responsible for exact casts.
        .int, .comptime_int => dest.* = try s.scalar(T, try readIntCarried(T, reach, deserializer)),
        .float, .comptime_float => {
            if (comptime @hasDecl(DeserializerType, "has_no_wide_floats") and @typeInfo(T) == .float and @bitSizeOf(T) > 64) wideFloat(T);
            dest.* = try s.scalar(T, if (@hasDecl(DeserializerType, "readFloat"))
                try deserializer.readFloat(T)
            else
                try decodeFloatNumber(T, try deserializer.readNumber()));
        },
        .optional => |info| try deserializeOptional(s, T, info, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, .{}, rc),
        .@"enum" => dest.* = try s.enumOf(T, try decodeEnumValue(T, allocator, deserializer, cfg, reach, rc)),
        .@"union" => |info| try deserializeUnion(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc),
        .array => |info| try deserializeArray(s, T, info, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc),
        .pointer => |info| try deserializePointer(s, T, info, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, .{}, rc),
        .@"struct" => |info| {
            if (T == Timestamp) {
                try s.timestamp(dest, try readTimestamp(allocator, deserializer, rc));
            } else if (T == Uuid) {
                // Its bytes are all of it, in a `Uuid` and in a layout.
                if (comptime @TypeOf(rc) != NoRead) return resume_read.uuid(std.mem.asBytes(dest), deserializer, rc);
                dest.* = try s.scalar(T, try readUuid(allocator, deserializer));
            } else if (comptime isNativeItem(T)) {
                if (!@hasDecl(DeserializerType, "native_format") or DeserializerType.native_format != T.zerde_native) {
                    @compileError("format " ++ @typeName(DeserializerType) ++ " cannot read a " ++ @typeName(T) ++ ", an item of " ++ @tagName(T.zerde_native));
                }
                dest.* = try s.scalar(T, try deserializer.readNative(T, allocator));
            } else if (T == ByteString) {
                try readByteString(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, .{}, rc);
            } else if (comptime isRaw(T)) {
                dest.* = try s.bytesOf(T, try readRawSlice(@TypeOf(s), T, allocator, deserializer, .{}, rc));
            } else if (comptime isSortedMap(T)) {
                try deserializeSortedMap(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, .{}, rc);
            } else {
                try deserializeStruct(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
            }
        },
        else => @compileError("zerde cannot deserialize " ++ @typeName(T)),
    }
}

/// An optional: null, or a value read as its child is, with the child's `bounds` if the field has any. A resumable
/// read decides once (`phase` 0), at the head of the value, and goes on into the child from then on.
fn deserializeOptional(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Optional,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    if (@typeInfo(info.child) == .optional) {
        @compileError("a nested optional is only supported as a struct field, where an absent field and null differ: " ++ @typeName(T));
    }
    untagged.assertOptionalChild(info.child);
    var local: ReadLevel = .{};
    const level = enterRead(rc, &local);
    defer leaveRead(rc);
    const first = level.phase == 0;
    if (first) {
        if (try readNullIfPresent(info.child, deserializer)) {
            try s.none(T, dest);
            level.* = .{};
            return;
        }
        level.phase = 1;
    }
    const child_dest = s.someDest(T, dest, first);
    if (comptime bounds.isDefault()) {
        try deserializeValue(s, info.child, child_dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
    } else {
        try deserializeBounded(s, info.child, bounds, child_dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
    }
    level.* = .{};
}

fn deserializeUnion(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Union,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    if (info.tag_type == null) @compileError("a union without a tag type cannot be deserialized: " ++ @typeName(T));
    comptime meta.checkUnionRepr(T);
    if (comptime meta.unionRepr(T) == .untagged) return deserializeUntagged(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
    const borrowed_strings = borrowsStrings(deserializer);
    const integer_keys = comptime unionHasIntegerKeys(T, info, cfg);
    assertIntegerKeys(T, DeserializerType, integer_keys);
    if (comptime @TypeOf(rc) != NoRead) return resume_read.unionValue(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
    if (comptime @hasDecl(DeserializerType, "has_no_names")) return deserializeNumberedUnion(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);

    switch (try deserializer.peekKind()) {
        .string => {
            if (comptime @hasDecl(DeserializerType, "readStringShort")) {
                const cap = comptime longestVariantName(T, info, cfg);
                var buffer: [cap]u8 = undefined;
                const name = switch (try deserializer.readStringShort(cap, &buffer)) {
                    .text => |bytes| bytes,
                    .long => return error.InvalidEnumTag,
                };
                return readVoidVariant(s, T, info, dest, cfg, .{ .text = name });
            }
            const token = try deserializer.readString(allocator);
            defer token.deinit(allocator);
            return readVoidVariant(s, T, info, dest, cfg, .{ .text = token.bytes });
        },
        .number => {
            if (!integer_keys) return error.UnexpectedType;
            return readVoidVariant(s, T, info, dest, cfg, .{ .integer = try readIntegerToken(deserializer) });
        },
        .object => {
            try deserializer.beginObject();
            // The key is compared with the variants' names where it is read, and not kept: it is not allocated,
            // so nothing is left behind it once the payload allocates.
            const cap = comptime longestVariantName(T, info, cfg);
            var buffer: [cap]u8 = undefined;
            const key = (try nextUnionKey(deserializer, allocator, cap, &buffer)) orelse return error.LengthMismatch;
            defer key.deinit(allocator);

            var matched = false;
            inline for (info.field_names, info.field_types) |name, FieldType| {
                const matches = variantIs(T, name, cfg, key.value);
                if (FieldType != void and matches) {
                    matched = true;
                    try deserializeFieldValue(s, FieldType, s.unionDest(T, name, dest, true), allocator, deserializer, cfg, memberReach(DeserializerType, T, name, FieldType, cfg), diagnostics, track_diagnostics, name, meta.effectiveBounds(T, name, cfg), rc);
                }
            }
            if (!matched) return error.InvalidEnumTag;
            errdefer s.free(T, allocator, dest.*, borrowed_strings);

            // A union is one entry: a second one is not another variant.
            var extra_buffer: [cap]u8 = undefined;
            if (try nextUnionKey(deserializer, allocator, cap, &extra_buffer)) |extra| {
                extra.deinit(allocator);
                return error.LengthMismatch;
            }
        },
        else => return error.UnexpectedType,
    }
}

/// A union of a format without names: the number of the tag, as of an enum, and then the payload.
fn deserializeNumberedUnion(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Union,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const Tag = info.tag_type.?;
    const tag = try deserializer.readEnumTag(Tag);
    inline for (info.field_names, info.field_types) |name, FieldType| {
        if (tag == @field(Tag, name)) {
            if (FieldType == void) return s.unionVoid(T, name, dest);
            return deserializeFieldValue(s, FieldType, s.unionDest(T, name, dest, true), allocator, deserializer, cfg, .{}, diagnostics, track_diagnostics, name, meta.effectiveBounds(T, name, cfg), rc);
        }
    }
    // A value without a name of a non-exhaustive tag type is no variant.
    return error.InvalidEnumTag;
}

/// An untagged union (`untagged.zig`): the variant is the one that takes the kind of the next value, which is only peeked.
/// A resumable read decides once (`phase` 0), at the head of the value, and goes on into the same variant (`pick`) from then
/// on, as `deserializeOptional` does. A read of the whole input takes the same path with a local level.
fn deserializeUntagged(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Union,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    comptime assertUntaggedReadable(DeserializerType, T);
    const plan = comptime untagged.plan(T, cfg, untagged.formOf(DeserializerType));
    var local: ReadLevel = .{};
    const level = enterRead(rc, &local);
    defer leaveRead(rc);
    const first = level.phase == 0;
    if (first) {
        const index = try pickVariant(plan, deserializer) orelse return error.UnexpectedType;
        inline for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
            if (FieldType == void and index == i) {
                try deserializer.readNull();
                try s.unionVoid(T, name, dest);
                level.* = .{};
                return;
            }
        }
        level.pick = index;
        level.phase = 1;
    }
    inline for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
        if (FieldType != void and level.pick == i) {
            try deserializeVariantPayload(s, FieldType, s.unionDest(T, name, dest, first), allocator, deserializer, cfg, memberReach(DeserializerType, T, name, FieldType, cfg), diagnostics, track_diagnostics, meta.effectiveBounds(T, name, cfg), rc);
        }
    }
    level.* = .{};
}

/// The variant of an untagged union that takes the next value, from its kind alone (nothing is taken); null when none does.
/// With both an integer and a float variant, a number goes by its token: an integer token that fits the integer variant's type
/// goes to it, any other number to the float variant. With one of them, to it.
fn pickVariant(comptime plan: untagged.Plan, deserializer: anytype) anyerror!?usize {
    const kind = try deserializer.peekKind();
    // Where the two empty containers are one text, which reads as an object, it is the empty list of a union that takes no object.
    const array = plan.by_value[@backingInt(ValueKind.array)];
    if (comptime untagged.formOf(@TypeOf(deserializer.*)).empty_list_is_empty_object and array != null and plan.by_value[@backingInt(ValueKind.object)] == null) {
        if (kind == .object and try deserializer.peekEmptyContainer()) return array;
    }
    if (kind != .number) return plan.by_value[@backingInt(kind)];
    if (comptime plan.integer != null and plan.float != null and plan.integer.? != plan.float.?) {
        if (comptime !@hasDecl(@TypeOf(deserializer.*), "peekIntegerFits")) {
            @compileError("format " ++ @typeName(@TypeOf(deserializer.*)) ++ " cannot tell an integer from a float before reading it");
        }
        return if (try deserializer.peekIntegerFits(plan.integer_type.?)) plan.integer else plan.float;
    }
    return plan.integer orelse plan.float;
}

/// A string that is only compared with names the type declares: the bytes if they fit the `cap` the caller
/// gave, which lie in the input or in the caller's buffer and are valid until the next read, or `.long` when
/// they are longer than every name, so it is none of them. A format that has `readStringShort` reads a name
/// without allocating, the escaped and chunked kinds included.
pub const ShortText = union(enum) {
    text: []const u8,
    long,
};

/// A map key, as `ShortText`, or an integer (`supports_integer_keys`).
pub const ObjectKeyShort = union(enum) {
    text: []const u8,
    integer: i128,
    long,
};

/// The length in bytes of the longest text key of a union's variants, or of an enum's names, which a key
/// is compared with.
pub fn longestVariantName(comptime T: type, comptime info: std.builtin.Type.Union, comptime cfg: anytype) usize {
    return longestTextKey(T, info.field_names, cfg);
}

pub fn longestEnumName(comptime info: std.builtin.Type.Enum) usize {
    comptime {
        var longest: usize = 0;
        for (info.field_names) |name| longest = @max(longest, name.len);
        return longest;
    }
}

/// The length in bytes of the longest text key of a struct's fields.
pub fn longestFieldName(comptime T: type, comptime cfg: anytype) usize {
    return longestTextKey(T, @typeInfo(T).@"struct".field_names, cfg);
}

fn longestTextKey(comptime T: type, comptime names: anytype, comptime cfg: anytype) usize {
    comptime {
        var longest: usize = 0;
        for (names) |name| {
            switch (meta.effectiveFieldKey(T, name, cfg)) {
                .text => |text| longest = @max(longest, text.len),
                .integer => {},
            }
        }
        return longest;
    }
}

/// The next key of a union's map: read into `buffer` or the input without allocating by a format with
/// `nextObjectKeyShort`, and as a token of the allocator's by any other.
const UnionKey = struct {
    value: ObjectKeyShort,
    token: ?StringToken = null,

    fn deinit(self: UnionKey, allocator: Allocator) void {
        if (self.token) |token| token.deinit(allocator);
    }
};

fn nextUnionKey(deserializer: anytype, allocator: Allocator, comptime cap: usize, buffer: *[cap]u8) anyerror!?UnionKey {
    if (comptime @hasDecl(@TypeOf(deserializer.*), "nextObjectKeyShort")) {
        const key = (try deserializer.nextObjectKeyShort(cap, buffer)) orelse return null;
        return .{ .value = key };
    }
    const token = (try deserializer.nextObjectField(allocator)) orelse return null;
    return .{ .value = .{ .text = token.bytes }, .token = token };
}

pub fn unionHasIntegerKeys(comptime T: type, comptime info: std.builtin.Type.Union, comptime cfg: anytype) bool {
    return anyIntegerKey(T, info.field_names, cfg);
}

fn anyIntegerKey(comptime T: type, comptime names: anytype, comptime cfg: anytype) bool {
    inline for (names) |name| {
        if (meta.effectiveFieldKey(T, name, cfg) == .integer) return true;
    }
    return false;
}

fn assertIntegerKeys(comptime T: type, comptime DeserializerType: type, comptime needed: bool) void {
    if (needed and !@hasDecl(DeserializerType, "supports_integer_keys") and !@hasDecl(DeserializerType, "has_no_names")) {
        @compileError("format " ++ @typeName(DeserializerType) ++ " does not support integer keys: " ++ @typeName(T));
    }
}

pub fn variantHasText(comptime T: type, comptime name: []const u8, comptime cfg: anytype, bytes: []const u8) bool {
    return switch (comptime meta.effectiveFieldKey(T, name, cfg)) {
        .text => |text| std.mem.eql(u8, bytes, text),
        .integer => false,
    };
}

pub fn variantHasInteger(comptime T: type, comptime name: []const u8, comptime cfg: anytype, number: i128) bool {
    return switch (comptime meta.effectiveFieldKey(T, name, cfg)) {
        .text => false,
        .integer => |key| key == number,
    };
}

/// Whether the key names variant `name`, by its text or its integer; a key of another kind names none.
pub fn variantIs(comptime T: type, comptime name: []const u8, comptime cfg: anytype, key: anytype) bool {
    return switch (key) {
        .text => |bytes| variantHasText(T, name, cfg, bytes),
        .integer => |number| variantHasInteger(T, name, cfg, number),
        else => false,
    };
}

/// A union read as a variant that has no payload, which `key` names: `error.InvalidEnumTag` when no such variant does.
pub fn readVoidVariant(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Union,
    dest: *@TypeOf(s).Of(T),
    comptime cfg: anytype,
    key: ObjectKeyShort,
) anyerror!void {
    inline for (info.field_names, info.field_types) |name, FieldType| {
        if (FieldType == void and variantIs(T, name, cfg, key)) {
            try s.unionVoid(T, name, dest);
            return;
        }
    }
    return error.InvalidEnumTag;
}

/// A time: the format's native form where it has one (`readTimestamp`), else the RFC 3339 text.
fn readTimestamp(allocator: Allocator, deserializer: anytype, rc: anytype) anyerror!Timestamp {
    if (comptime @TypeOf(rc) != NoRead) return resume_read.timestamp(deserializer, rc);
    if (comptime @hasDecl(@TypeOf(deserializer.*), "readTimestamp")) return deserializer.readTimestamp(allocator);
    return readTimestampText(allocator, deserializer);
}

/// A time written as a text (`Timestamp.parse`).
pub fn readTimestampText(allocator: Allocator, deserializer: anytype) anyerror!Timestamp {
    if (comptime @hasDecl(@TypeOf(deserializer.*), "readStringShort")) {
        var buffer: [Timestamp.max_read_text]u8 = undefined;
        return switch (try deserializer.readStringShort(buffer.len, &buffer)) {
            .text => |bytes| Timestamp.parse(bytes),
            // Longer than any text that `parse` takes.
            .long => error.InvalidTimestamp,
        };
    }
    const token = try deserializer.readString(allocator);
    defer token.deinit(allocator);
    return Timestamp.parse(token.bytes);
}

fn readUuid(allocator: Allocator, deserializer: anytype) anyerror!Uuid {
    if (comptime @hasDecl(@TypeOf(deserializer.*), "readUuid")) return deserializer.readUuid(allocator);
    return readUuidText(allocator, deserializer);
}

/// A UUID written as its text (`Uuid.parse`).
pub fn readUuidText(allocator: Allocator, deserializer: anytype) anyerror!Uuid {
    if (comptime @hasDecl(@TypeOf(deserializer.*), "readStringShort")) {
        var buffer: [Uuid.text_len]u8 = undefined;
        return switch (try deserializer.readStringShort(buffer.len, &buffer)) {
            .text => |bytes| Uuid.parse(bytes),
            .long => error.InvalidUuid,
        };
    }
    const token = try deserializer.readString(allocator);
    defer token.deinit(allocator);
    return Uuid.parse(token.bytes);
}

/// Whether a format may hold a `T` as an item of its own, which `peekKind` does not name.
fn isNative(comptime T: type) bool {
    return T == Timestamp or T == Uuid or isRaw(T) or isNativeItem(T);
}

/// `readIntOf`, from text or a number where the option `int_text` reaches the integer.
fn readIntCarried(comptime T: type, comptime reach: Reach, deserializer: anytype) anyerror!T {
    if (comptime reach.int_text) return deserializer.readIntText(T, meta.intTextMax(T));
    return readIntOf(T, deserializer);
}

/// An integer of type `T` from the deserializer, by its own `readInt` or through the common number token.
fn readIntOf(comptime T: type, deserializer: anytype) anyerror!T {
    if (@hasDecl(@TypeOf(deserializer.*), "readInt")) return deserializer.readInt(T);
    return decodeIntNumber(T, try deserializer.readNumber());
}

pub fn decodeIntNumber(comptime T: type, number: Number) Error!T {
    return switch (number) {
        .integer => |n| std.math.cast(T, n) orelse error.IntegerOverflow,
        // A float is not an integer even when its value is whole: `1.0` and `1` are different
        // tokens in CBOR, and accepting one for the other turns a type error into a silent cast. (JSON, whose
        // numbers have one type, and ZON have their own `readInt`, as has BSON for JavaScript's doubles.)
        .float => error.UnexpectedType,
    };
}

fn decodeFloatNumber(comptime T: type, number: Number) Error!T {
    return switch (number) {
        .integer => |n| narrowFloat(T, @floatFromInt(n)),
        .float => |n| narrowFloat(T, n),
    };
}

/// Narrows a parsed float to the field's type. A finite value too large for `T` is refused: rounding
/// it to infinity would turn an out-of-range number into a different, valid-looking one. An input
/// that is already infinite or NaN keeps that value.
pub fn narrowFloat(comptime T: type, wide: f64) Error!T {
    return narrowFloatFrom(T, wide);
}

/// `narrowFloat` for a source of any float width.
pub fn narrowFloatFrom(comptime T: type, wide: anytype) Error!T {
    const narrowed: T = @floatCast(wide);
    if (std.math.isInf(narrowed) and !std.math.isInf(wide)) return error.FloatOutOfRange;
    return narrowed;
}

/// Whether `deserializer` reads only the deterministic encoding (`isStrict`); a format without the capability is never strict.
pub fn readsStrict(deserializer: anytype) bool {
    if (comptime !@hasDecl(@TypeOf(deserializer.*), "isStrict")) return false;
    return deserializer.isStrict();
}

/// Whether `deserializer` hands out slices of its input, which a read then neither copies nor frees.
fn borrowsStrings(deserializer: anytype) bool {
    return @hasDecl(@TypeOf(deserializer.*), "borrowStrings") and deserializer.borrowStrings();
}

/// The integer key of a union that the next number is, which CBOR alone carries: a float names no key.
pub fn readIntegerToken(deserializer: anytype) anyerror!i128 {
    return decodeIntNumber(i128, try deserializer.readNumber());
}

/// The integer that the number of an enum `T` is read as: `i128`, so that a number that its tag type does not hold names no
/// tag, or the tag type where that is wider.
fn EnumNumber(comptime T: type) type {
    const Tag = @typeInfo(T).@"enum".tag_type;
    return if (std.math.maxInt(Tag) > std.math.maxInt(i128)) Tag else i128;
}

/// An enum read from a number: its tag. A strict read takes only the form the writer uses, which for an enum written as its name is
/// the name, and the number only for a value without one.
pub fn enumFromNumber(comptime T: type, comptime cfg: anytype, deserializer: anytype) anyerror!T {
    const strict = comptime meta.effectiveEnumRepr(T, cfg) == .name;
    if (comptime strict and @typeInfo(T).@"enum".mode == .exhaustive) if (readsStrict(deserializer)) return error.NonDeterministicEncoding;
    const value = try enumFromInt(T, try readIntOf(EnumNumber(T), deserializer));
    if (comptime strict) if (readsStrict(deserializer) and !isUnnamed(T, value)) return error.NonDeterministicEncoding;
    return value;
}

/// The enum of the tag `number`.
fn enumFromInt(comptime T: type, number: EnumNumber(T)) error{InvalidEnumTag}!T {
    const tag = std.math.cast(@typeInfo(T).@"enum".tag_type, number) orelse return error.InvalidEnumTag;
    return std.enums.fromInt(T, tag) orelse error.InvalidEnumTag;
}

fn decodeEnumValue(comptime T: type, allocator: Allocator, deserializer: anytype, comptime cfg: anytype, comptime reach: Reach, rc: anytype) anyerror!T {
    const DeserializerType = @TypeOf(deserializer.*);
    // The text of the number; any other token is read as without the option.
    if (comptime reach.int_text) {
        if (try deserializer.peekKind() == .string) {
            return enumFromInt(T, try deserializer.readIntText(EnumNumber(T), meta.intTextMax(@typeInfo(T).@"enum".tag_type)));
        }
    }
    if (@hasDecl(DeserializerType, "readEnumTag")) {
        // An enum written as its number reads only a number. A format that cannot tell (`bin`) has only the number.
        if (comptime meta.effectiveEnumRepr(T, cfg) == .integer and @hasDecl(DeserializerType, "peekKind")) {
            if (try deserializer.peekKind() != .number) return error.UnexpectedType;
            return enumFromNumber(T, cfg, deserializer);
        }
        return try deserializer.readEnumTag(T);
    }
    if (comptime @TypeOf(rc) != NoRead) return resume_read.enumValue(T, deserializer, cfg, rc);

    return switch (try deserializer.peekKind()) {
        .string => blk: {
            // An enum written as its number reads only a number.
            if (comptime meta.effectiveEnumRepr(T, cfg) == .integer) return error.UnexpectedType;
            if (comptime @hasDecl(DeserializerType, "readStringShort")) {
                const cap = comptime longestEnumName(@typeInfo(T).@"enum");
                var buffer: [cap]u8 = undefined;
                break :blk switch (try deserializer.readStringShort(cap, &buffer)) {
                    .text => |bytes| std.meta.stringToEnum(T, bytes) orelse error.InvalidEnumTag,
                    .long => error.InvalidEnumTag,
                };
            }
            const token = try deserializer.readString(allocator);
            defer token.deinit(allocator);
            break :blk std.meta.stringToEnum(T, token.bytes) orelse error.InvalidEnumTag;
        },
        .number => try enumFromNumber(T, cfg, deserializer),
        else => error.UnexpectedType,
    };
}

/// Writes the sentinel of a `[N:s]Child`, which is no element and so not in the input.
pub fn setSentinel(comptime T: type, dest: *T) void {
    const info = @typeInfo(T).array;
    if (comptime info.sentinel()) |end| dest[info.len] = end;
}

fn deserializeArray(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Array,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const borrowed_strings = borrowsStrings(deserializer);
    if (comptime @TypeOf(rc) != NoRead) return resume_read.array(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);

    if (comptime @TypeOf(s).Of(T) == T) setSentinel(T, dest);

    if (info.child == u8) {
        const place: FixedPlace = .{ .dest = dest[0..info.len] };
        if (comptime reach.bytes == .uuid) if (try deserializer.peekKind() == .string) {
            _ = try place.dupe(u8, &(try readUuidText(allocator, deserializer)).bytes);
            return;
        };
        // A byte array is read from the format's byte-string token, never from a text string, or from a list of integers.
        switch (try readByteItem(deserializer, place, std.math.maxInt(usize), reach)) {
            // One that the reader had to build is in place.
            .bytes => |token| if (!token.allocated) {
                _ = try place.dupe(u8, token.bytes);
            },
            .none => return error.UnexpectedType,
            .list => |len| {
                if (len) |stated| if (stated != info.len) return error.LengthMismatch;
                // A list is held to the length that a byte string may have.
                if (info.len > stringLimit(deserializer)) return error.StringTooLong;
                try readByteItems(dest[0..info.len], len != null, allocator, deserializer, cfg, diagnostics, track_diagnostics);
            },
        }
        return;
    }

    const known_len = try beginArrayWithKnownLen(deserializer);
    if (known_len) |len| {
        if (len != info.len) return error.LengthMismatch;
    }
    // The elements read so far are released if a later one fails.
    var initialized: usize = 0;
    errdefer for (dest[0..initialized]) |item| s.free(info.child, allocator, item, borrowed_strings);

    if (known_len) |_| {
        if (@hasDecl(DeserializerType, "finishKnownLenArray")) {
            inline for (0..info.len) |index| {
                try deserializeIndexedValue(s, info.child, &dest[index], allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, rc);
                initialized = index + 1;
            }
            try deserializer.finishKnownLenArray();
        } else {
            inline for (0..info.len) |index| {
                if (!try deserializer.nextArrayItem()) return error.LengthMismatch;
                try deserializeIndexedValue(s, info.child, &dest[index], allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, rc);
                initialized = index + 1;
            }
            if (try deserializer.nextArrayItem()) return error.LengthMismatch;
        }
        return;
    }

    var index: usize = 0;
    while (try deserializer.nextArrayItem()) {
        if (index >= info.len) return error.LengthMismatch;
        try deserializeIndexedValue(s, info.child, &dest[index], allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, rc);
        index += 1;
        initialized = index;
    }

    if (index != info.len) return error.LengthMismatch;
}

/// How many of the `len` items that a container's head states are allocated before the first is read (`sizing.firstItems`). A sink
/// of fixed regions has its sizes from one exact allocation, and a format that holds the whole document has seen every item.
pub fn firstItems(comptime Sink: type, comptime Item: type, deserializer: anytype, len: usize) usize {
    if (comptime @hasDecl(Sink, "fixed_regions") or !@hasDecl(@TypeOf(deserializer.*), "bytesLeft")) return len;
    return sizing.firstItems(len, @sizeOf(Item), deserializer.bytesLeft(), deserializer.openDepth());
}

/// Makes room for the item at `index` of a list of `len`: twice the items, and `len` in the end.
pub fn growList(comptime Item: type, allocator: Allocator, items: *[]Item, index: usize, len: usize) Allocator.Error!void {
    if (comptime @sizeOf(Item) == 0) return;
    if (index < items.len) return;
    items.* = try allocator.realloc(items.*, @min(len, items.len *| 2));
}

/// Whether the binary format reads a `T` from no byte: a struct of nothing but such fields, or a pointer to such a value.
/// Everything else starts with a byte at least, an array with its length. A type that reaches itself this way ends at
/// the nesting limit before it takes memory, so it counts as one that reads bytes.
fn takesNoInput(comptime T: type) bool {
    return takesNoInputSeen(T, &.{});
}

fn takesNoInputSeen(comptime T: type, comptime seen: []const type) bool {
    for (seen) |earlier| if (earlier == T) return false;
    switch (@typeInfo(T)) {
        .void => return true,
        .@"struct" => |info| {
            if (meta.isPacked(T)) return false;
            inline for (info.field_types) |Field| if (!takesNoInputSeen(Field, seen ++ .{T})) return false;
            return true;
        },
        .pointer => |info| return info.size == .one and takesNoInputSeen(info.child, seen ++ .{T}),
        else => return false,
    }
}

/// The bytes that the pointers of a `T` that `takesNoInput` allocate.
fn sizeBehind(comptime T: type) usize {
    var total: usize = 0;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_types) |Field| {
            total += sizeBehind(Field);
        },
        .pointer => |info| total = @sizeOf(info.child) + sizeBehind(info.child),
        else => {},
    }
    return total;
}

/// The slot after the items of `items`, to read the next one into where it stays; the slots of a new buffer are `fresh`. The
/// caller counts it once it holds a value.
fn nextSlot(s: anytype, comptime Item: type, allocator: Allocator, items: *std.ArrayList(Item)) Allocator.Error!*Item {
    if (items.items.len == items.capacity) {
        try items.ensureUnusedCapacity(allocator, 1);
        @TypeOf(s).fresh(items.unusedCapacitySlice());
    }
    return &items.unusedCapacitySlice()[0];
}

fn deserializePointer(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Pointer,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const borrowed_strings = borrowsStrings(deserializer);
    const Out = @TypeOf(s).Of;

    // What a read allocates has the alignment of the element and no sentinel.
    if (comptime info.sentinel() != null or (info.attrs.@"align" orelse 1) > @alignOf(info.child)) @compileError("zerde cannot deserialize " ++ @typeName(T));
    switch (info.size) {
        .slice => {
            if (info.child == u8) {
                if (comptime @TypeOf(rc) != NoRead) {
                    try resume_read.textInto(s, T, dest, 3, allocator, deserializer, bounds, rc);
                    return;
                }
                const token = if (comptime hasMax(bounds) and @hasDecl(DeserializerType, "readStringMax"))
                    try deserializer.readStringMax(allocator, bounds.max_len)
                else
                    try deserializer.readString(allocator);
                errdefer token.deinit(allocator);
                try checkLength(bounds, token.bytes.len);
                // An aliased read hands the input's own bytes back, except to a field the caller may write to. A sink of another
                // layout keeps no slice, so it always takes the span.
                const aliases = comptime info.attrs.@"const" or Out(T) != T;
                if ((borrowed_strings and aliases) or token.allocated) {
                    dest.* = try s.text(T, token.bytes);
                    return;
                }
                dest.* = try s.text(T, try allocator.dupe(info.child, token.bytes));
                return;
            }
            if (comptime @TypeOf(rc) != NoRead) return resume_read.list(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, bounds, rc);

            const known_len = switch (try deserializer.beginList()) {
                .items => |len| len,
                .none => {
                    dest.* = try s.list(T, try emptyFromNull(Out(info.child), allocator, bounds, reach));
                    return;
                },
            };
            if (known_len) |len| {
                // Bounds are checked before the allocation they exist to limit.
                try checkLength(bounds, len);
                // Where an item takes no input, the input ends neither the loop nor the memory: a limit does.
                if (comptime @hasDecl(DeserializerType, "claimFreeItems") and takesNoInput(info.child)) {
                    try deserializer.claimFreeItems(len, @max(1, @sizeOf(Out(info.child)) + sizeBehind(info.child)));
                }
                var items = try allocator.alloc(Out(info.child), firstItems(@TypeOf(s), Out(info.child), deserializer, len));
                errdefer allocator.free(items);
                @TypeOf(s).fresh(items);

                var initialized: usize = 0;
                errdefer {
                    for (items[0..initialized]) |item| s.free(info.child, allocator, item, borrowed_strings);
                }

                if (@hasDecl(DeserializerType, "finishKnownLenArray")) {
                    for (0..len) |index| {
                        try growList(Out(info.child), allocator, &items, index, len);
                        try deserializeElement(s, info.child, &items[index], allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, bounds, rc);
                        initialized = index + 1;
                    }
                    try deserializer.finishKnownLenArray();
                } else {
                    for (0..len) |index| {
                        if (!try deserializer.nextArrayItem()) return error.LengthMismatch;
                        try growList(Out(info.child), allocator, &items, index, len);
                        try deserializeElement(s, info.child, &items[index], allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, bounds, rc);
                        initialized = index + 1;
                    }

                    if (try deserializer.nextArrayItem()) return error.LengthMismatch;
                }

                dest.* = try s.list(T, items);
                return;
            }

            var items: std.ArrayList(Out(info.child)) = .empty;
            errdefer {
                for (items.items) |item| s.free(info.child, allocator, item, borrowed_strings);
                items.deinit(allocator);
            }

            while (try deserializer.nextArrayItem()) {
                if (items.items.len >= bounds.max_len) return error.LengthOutOfBounds;
                const slot = try nextSlot(s, Out(info.child), allocator, &items);
                try deserializeElement(s, info.child, slot, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, items.items.len, bounds, rc);
                items.items.len += 1;
            }
            try checkLength(bounds, items.items.len);

            dest.* = try s.list(T, try items.toOwnedSlice(allocator));
        },
        .one => {
            // A string literal's type is text, read as a slice of it is: the length of the array is its one length.
            if (comptime isTextLiteral(info.child)) {
                const len = @typeInfo(info.child).array.len;
                const Slice = []const u8;
                var text: Out(Slice) = undefined;
                deserializePointer(s, Slice, @typeInfo(Slice).pointer, &text, allocator, deserializer, cfg, .{}, diagnostics, track_diagnostics, .{ .min_len = len, .max_len = len }, rc) catch |err| switch (err) {
                    error.LengthOutOfBounds => return error.LengthMismatch,
                    else => return err,
                };
                dest.* = try s.literal(T, allocator, text, borrowed_strings);
                return;
            }
            if (comptime @TypeOf(rc) != NoRead) return resume_read.one(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
            if (@hasDecl(DeserializerType, "enterPointer")) try deserializer.enterPointer();
            defer if (@hasDecl(DeserializerType, "leavePointer")) deserializer.leavePointer();
            const ptr = try allocator.create(Out(info.child));
            errdefer allocator.destroy(ptr);
            try deserializeValue(s, info.child, ptr, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
            dest.* = ptr;
        },
        else => @compileError("zerde cannot deserialize " ++ @typeName(T)),
    }
}

fn beginArrayWithKnownLen(deserializer: anytype) anyerror!?usize {
    const DeserializerType = @TypeOf(deserializer.*);
    if (@hasDecl(DeserializerType, "beginArrayLen")) {
        return try deserializer.beginArrayLen();
    }

    try deserializer.beginArray();
    return null;
}

/// The head of a byte field (`ByteItem`), with the choice of `bytes` for a format that takes one. A byte string that the reader has
/// to build is in `memory`, an `Allocator` or a `FixedPlace`.
inline fn readByteItem(deserializer: anytype, memory: anytype, comptime max: usize, comptime reach: Reach) anyerror!ByteItem {
    const item: ByteItem = if (comptime untagged.formOf(@TypeOf(deserializer.*)).bytes_choice)
        try deserializer.readByteItem(memory, max, reach.bytes)
    else
        try deserializer.readByteItem(memory, max);
    if (comptime reach.deny_byte_lists) if (item == .list) return error.UnexpectedType;
    return item;
}

/// The reader's `max_string_len`, which a format without one does not bound.
fn stringLimit(deserializer: anytype) usize {
    if (@hasDecl(@TypeOf(deserializer.*), "maxStringLen")) return deserializer.maxStringLen();
    return std.math.maxInt(usize);
}

/// A `ByteString` into `dest`: as the format reads a byte string or a list of integers, or for a resumable read as it arrives
/// (`typed_resume.textInto`).
fn readByteString(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    if (comptime @TypeOf(rc) != NoRead) return resume_read.textInto(s, T, dest, 2, allocator, deserializer, bounds, rc);
    dest.* = try s.bytesOf(T, try readByteSlice(allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds));
}

/// Reads a variable-length byte string into memory the caller owns, or into the input when the
/// parse aliases it. A null is empty.
fn readByteSlice(
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
) anyerror![]const u8 {
    switch (try readByteItem(deserializer, allocator, bounds.max_len, reach)) {
        .bytes => |token| {
            errdefer token.deinit(allocator);
            try checkLength(bounds, token.bytes.len);
            if (borrowsStrings(deserializer)) return token.bytes;
            if (token.allocated) return token.bytes;
            return allocator.dupe(u8, token.bytes);
        },
        .list => |len| return readByteList(allocator, deserializer, len, cfg, diagnostics, track_diagnostics, bounds),
        .none => return emptyFromNull(u8, allocator, bounds, reach),
    }
}

/// The empty value of a list, a `SortedMap` or a `ByteString` that a null stands for, unless `deny_null_lists` refuses the
/// null. A field default is not used: the input stated a value.
fn emptyFromNull(comptime Item: type, allocator: Allocator, comptime bounds: meta.Bounds, comptime reach: Reach) anyerror![]Item {
    if (reach.deny_null_lists) return error.UnexpectedType;
    try checkLength(bounds, 0);
    return allocator.alloc(Item, 0);
}

/// The bytes of a list of integers that has begun, each read as a `u8` field is, in one allocation of their exact number. The
/// number is held to what a byte string's length is: `bounds.max_len` and the reader's `max_string_len`. A list whose length the
/// format does not state is counted first, on a copy of the reader, which holds no memory of its own, since a list of numbers
/// records no key.
fn readByteList(
    allocator: Allocator,
    deserializer: anytype,
    known_len: ?usize,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
) anyerror![]const u8 {
    const len = known_len orelse blk: {
        var probe = deserializer.*;
        var count: usize = 0;
        var item: u8 = undefined;
        // A failure is the read's, so the reader stands where it happened.
        errdefer deserializer.* = probe;
        while (try probe.nextArrayItem()) {
            count += 1;
            try checkByteCount(bounds, stringLimit(deserializer), count);
            try deserializeIndexedValue(TypedSink{}, u8, &item, allocator, &probe, cfg, .{}, diagnostics, track_diagnostics, count - 1, NoRead{});
        }
        break :blk count;
    };
    try checkByteCount(bounds, stringLimit(deserializer), len);
    const bytes = try allocator.alloc(u8, len);
    errdefer allocator.free(bytes);
    try readByteItems(bytes, known_len != null, allocator, deserializer, cfg, diagnostics, track_diagnostics);
    try checkLength(bounds, len);
    return bytes;
}

/// Reads the items of the list of bytes that has begun into `bytes`, which has room for exactly as many as the list should have
/// (`error.LengthMismatch` otherwise). `stated` says that the format stated the list's length, which the caller has compared.
fn readByteItems(
    bytes: []u8,
    stated: bool,
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const counted = stated and @hasDecl(DeserializerType, "finishKnownLenArray");
    for (bytes, 0..) |*byte, index| {
        if (!counted and !try deserializer.nextArrayItem()) return error.LengthMismatch;
        try deserializeIndexedValue(TypedSink{}, u8, byte, allocator, deserializer, cfg, .{}, diagnostics, track_diagnostics, index, NoRead{});
    }
    if (counted) {
        if (@hasDecl(DeserializerType, "finishKnownLenArray")) try deserializer.finishKnownLenArray();
    } else if (try deserializer.nextArrayItem()) return error.LengthMismatch;
}

/// Refuses a list of `count` bytes that no byte string of the field could hold.
fn checkByteCount(comptime bounds: meta.Bounds, string_limit: usize, count: usize) error{ LengthOutOfBounds, StringTooLong }!void {
    if (count > bounds.max_len and bounds.max_len < string_limit) return error.LengthOutOfBounds;
    if (count > string_limit) return error.StringTooLong;
}

/// Reads the next item as raw bytes into memory the caller owns, or into the input when the parse aliases it.
fn readRawSlice(comptime Sink: type, comptime T: type, allocator: Allocator, deserializer: anytype, comptime bounds: meta.Bounds, rc: anytype) anyerror![]const u8 {
    if (comptime @TypeOf(rc) != NoRead) return resume_read.raw(Sink, T, allocator, deserializer, bounds, rc);
    const DeserializerType = @TypeOf(deserializer.*);
    if (!@hasDecl(DeserializerType, "readRaw") or DeserializerType.raw_format != T.zerde_raw_format) {
        @compileError("format " ++ @typeName(DeserializerType) ++ " cannot read a " ++ @tagName(T.zerde_raw_format) ++ " Raw item");
    }
    const token = try deserializer.readRaw(allocator);
    try checkLength(bounds, token.bytes.len);
    // A read into fixed regions keeps what the reader holds apart from the output: the validator's block comes from there.
    if (comptime bounds.validate != null) try runValidate(Sink, bounds, if (comptime @hasDecl(Sink, "fixed_regions")) deserializer.allocator else allocator, token.bytes);
    if (borrowsStrings(deserializer)) return token.bytes;
    return allocator.dupe(u8, token.bytes);
}

/// Runs the validator of a `Raw` field on `bytes`. With `validate_bytes` it runs on a fixed buffer of that size, taken from `allocator`
/// and given back after the call, whatever the sink: a validator that allocates more fails with `error.OutOfMemory`, so a test of the
/// typed read finds an understated bound. Without it a typed read passes `allocator` itself, and a read into fixed regions
/// (a sink that declares `fixed_regions`, `wire.WireSink`) is a compile error: no size function can know what a validator takes.
pub fn runValidate(comptime Sink: type, comptime bounds: meta.Bounds, allocator: Allocator, bytes: []const u8) anyerror!void {
    const validate = bounds.validate orelse return;
    const size = bounds.validate_bytes orelse {
        if (comptime @hasDecl(Sink, "fixed_regions")) {
            @compileError("a validator under a wire read takes its memory from the region that `wire.sizes` reserves, so it states how much: set `validate_bytes`, the most bytes it allocates for one item (0 for none)");
        }
        return validate(allocator, bytes);
    };
    const block = try allocator.alloc(u8, size);
    defer allocator.free(block);
    var fixed = std.heap.FixedBufferAllocator.init(block);
    try validate(fixed.allocator(), bytes);
}

/// The value of the declared field `field_index`, named by the input: `error.DuplicateField` when it was named before.
fn readNamedField(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    field_index: usize,
    seen: *[info.field_names.len]bool,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        if (field_index == i) {
            if (seen[i]) return duplicateField(field_name, diagnostics, track_diagnostics);
            try deserializeStructField(s, T, field_name, field_type, &@field(dest.*, field_name), allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
            seen[i] = true;
        }
    }
}

/// The compile errors of a struct that no read can build.
fn assertReadable(comptime T: type, comptime info: std.builtin.Type.Struct) void {
    if (info.is_tuple) @compileError("zerde cannot deserialize " ++ @typeName(T));
    // A read of the list's own members would take its capacity from the input.
    if (@hasField(T, "items") and @hasField(T, "capacity") and @hasDecl(T, "toOwnedSlice")) {
        @compileError("read a list into a slice, not into: " ++ @typeName(T));
    }
    for (info.field_names, info.field_attrs) |name, attrs| {
        if (attrs.@"comptime") @compileError("comptime struct fields are not supported: " ++ @typeName(T) ++ "." ++ name);
    }
}

fn deserializeStruct(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    comptime assertReadable(T, info);

    const DeserializerType = @TypeOf(deserializer.*);
    const borrowed_strings = borrowsStrings(deserializer);
    const repr = comptime meta.structRepr(T);
    if (comptime @TypeOf(rc) != NoRead) {
        if (comptime repr == .array) return resume_read.byPosition(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
        return resume_read.structValue(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
    }
    if (@hasDecl(DeserializerType, "beginStructOrdered")) {
        try deserializer.beginStructOrdered(T);

        var ordered_seen: [info.field_names.len]bool = @splat(false);
        errdefer freePartialStruct(s, T, allocator, dest, &ordered_seen, borrowed_strings);

        inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
            // Every member is there, so the outer null of a nested optional is a presence byte of its own.
            if (comptime !isNestedOptional(field_type)) {
                try deserializeFieldValue(s, field_type, &@field(dest.*, field_name), allocator, deserializer, cfg, .{}, diagnostics, track_diagnostics, field_name, meta.effectiveBounds(T, field_name, cfg), rc);
            } else {
                const at = startOf(deserializer, track_diagnostics);
                const absent = readNullIfPresent(field_type, deserializer) catch |err| {
                    if (track_diagnostics) noteFieldFailure(field_type, cfg, .{}, .{}, deserializer, diagnostics.?, at, err, field_name);
                    return err;
                };
                if (absent) {
                    try s.none(field_type, &@field(dest.*, field_name));
                } else {
                    try deserializeStructField(s, T, field_name, field_type, &@field(dest.*, field_name), allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
                }
            }
            ordered_seen[i] = true;
        }

        if (@hasDecl(DeserializerType, "endStructOrdered")) try deserializer.endStructOrdered(T);
        try s.check(T, allocator, dest);
        return;
    }

    // A struct by position is read from its array, or from a map with its names, which a strict read does not write.
    if (comptime repr == .array) {
        if (try deserializer.peekKind() != .object) return readByPosition(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
        if (readsStrict(deserializer)) return error.NonDeterministicEncoding;
    }

    assertIntegerKeys(T, DeserializerType, comptime structHasIntegerKeys(T, info, cfg));

    if (comptime meta.effectiveDeclaredInOrder(T, cfg) and @hasDecl(DeserializerType, "keyEncoder")) {
        assertDeclaredOrder(T, cfg, DeserializerType.keyEncoder);
        if (comptime !@hasDecl(DeserializerType, "nextObjectFieldIndex")) @compileError("a merge walk needs the field index of a key");
        if (deserializer.keysAscend()) return mergeStruct(s, T, info, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
    }

    try deserializer.beginObject();

    var seen: [info.field_names.len]bool = @splat(false);
    errdefer freePartialStruct(s, T, allocator, dest, &seen, borrowed_strings);

    // The members the type does not declare go to its extras field, when it has one.
    const extras_name = comptime meta.extrasField(T);
    if (comptime extras_name != null) checkExtrasField(T, info, DeserializerType);
    const extras_mark = if (comptime extras_name != null) deserializer.extrasMark() else {};

    if (@hasDecl(DeserializerType, "nextObjectFieldIndex")) {
        while (true) {
            switch (try deserializer.nextObjectFieldIndex(T, cfg)) {
                .end => break,
                .unknown => {
                    if (comptime extras_name != null) {
                        const key = try deserializer.unknownKey(allocator);
                        defer key.deinit(allocator);
                        try deserializer.captureExtra(key.bytes);
                    } else {
                        if (meta.effectiveDenyUnknownFields(T, cfg)) return unknownField(allocator, deserializer, null, diagnostics, track_diagnostics);
                        try deserializer.skipValue(allocator);
                    }
                },
                .field_index => |field_index| try readNamedField(s, T, info, field_index, &seen, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc),
            }
        }

        if (comptime extras_name != null) try storeExtras(s, T, info, allocator, deserializer, extras_mark, dest, &seen);
        try fillMissingFields(s, T, info, cfg, allocator, dest, &seen, diagnostics, track_diagnostics);
        try s.check(T, allocator, dest);
        return;
    }

    while (try deserializer.nextObjectField(allocator)) |object_field| {
        defer object_field.deinit(allocator);

        if (matchStructFieldIndexInfo(T, info, cfg, object_field.bytes)) |field_index| {
            try readNamedField(s, T, info, field_index, &seen, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
        } else {
            if (comptime extras_name != null) {
                try deserializer.captureExtra(object_field.bytes);
            } else {
                // Unknown-field policy also lives at the typed layer so every format behaves the same way.
                if (meta.effectiveDenyUnknownFields(T, cfg)) return unknownField(allocator, deserializer, object_field.bytes, diagnostics, track_diagnostics);
                try deserializer.skipValue(allocator);
            }
        }
    }

    if (comptime extras_name != null) try storeExtras(s, T, info, allocator, deserializer, extras_mark, dest, &seen);
    try fillMissingFields(s, T, info, cfg, allocator, dest, &seen, diagnostics, track_diagnostics);
    try s.check(T, allocator, dest);
}

/// A struct by position: an array of exactly its fields, in declaration order.
fn readByPosition(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const fields = info.field_names.len;
    const known_len = try beginArrayWithKnownLen(deserializer);
    if (known_len) |len| {
        if (len != fields) return error.LengthMismatch;
    }
    // Whether the array is counted off by its stated length, and not asked for each item.
    const counted = @hasDecl(DeserializerType, "finishKnownLenArray") and known_len != null;

    var seen: [fields]bool = @splat(false);
    errdefer freePartialStruct(s, T, allocator, dest, &seen, borrowsStrings(deserializer));

    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        if (!counted and !try deserializer.nextArrayItem()) return error.LengthMismatch;
        try deserializeStructField(s, T, field_name, field_type, &@field(dest.*, field_name), allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
        seen[i] = true;
    }
    if (counted) {
        if (@hasDecl(DeserializerType, "finishKnownLenArray")) try deserializer.finishKnownLenArray();
    } else if (try deserializer.nextArrayItem()) return error.LengthMismatch;
    try s.check(T, allocator, dest);
}

/// A `SortedMap`: the entries of a map of text keys. Every read refuses a repeated key (`error.DuplicateField`); a strict CBOR
/// read also refuses a key that does not sort after the one before it (`error.NonDeterministicEncoding`); any other read
/// (lenient CBOR, JSON) accepts the keys in any order and sorts the entries, so the value is always sorted and binary search
/// holds. A key is the input's own bytes in an aliased read and a copy otherwise; the entries are allocated as a list's items are
/// (`firstItems`) when the format states their number. `bounds.max_len` is checked before that allocation, and at each entry when the format does not
/// state it, and `bounds.elem` bounds each value.
fn deserializeSortedMap(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const Entry = T.Entry;
    const Out = @TypeOf(s).Of;
    const borrowed_strings = borrowsStrings(deserializer);
    if (comptime @TypeOf(rc) != NoRead) return resume_read.sortedMap(s, T, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, bounds, rc);
    if (!try deserializer.beginMap()) {
        dest.* = .{ .entries = try s.list([]const Entry, try emptyFromNull(Out(Entry), allocator, bounds, reach)) };
        return;
    }
    var items: std.ArrayList(Out(Entry)) = .empty;
    errdefer {
        for (items.items) |item| s.free(Entry, allocator, item, borrowed_strings);
        items.deinit(allocator);
    }
    if (comptime @hasDecl(DeserializerType, "objectLen")) {
        if (deserializer.objectLen()) |count| {
            // Bounds are checked before the allocation they exist to limit.
            try checkLength(bounds, count);
            try items.ensureTotalCapacityPrecise(allocator, firstItems(@TypeOf(s), Out(Entry), deserializer, count));
            @TypeOf(s).fresh(items.unusedCapacitySlice());
        }
    }
    var unsorted = false;
    var previous: ?[]const u8 = null;
    while (try nextSortedMapKey(deserializer, allocator)) |token| {
        errdefer token.deinit(allocator);
        if (items.items.len >= bounds.max_len) return error.LengthOutOfBounds;
        const key: []const u8 = if (borrowed_strings or token.allocated) token.bytes else try allocator.dupe(u8, token.bytes);
        // A key copied here is freed here on a failure; an escaped one is the token's, which is freed above.
        var owned = !borrowed_strings and !token.allocated;
        errdefer if (owned) allocator.free(@constCast(key));
        if (previous) |before| switch (sorted.order(before, key)) {
            .lt => {},
            .eq => return error.DuplicateField,
            // A strict CBOR read refuses a key out of order as it reads it (`cbor.Mode.strict`); any other read sorts the
            // entries when the map is done.
            .gt => unsorted = true,
        };
        previous = key;
        const slot = try nextSlot(s, Out(Entry), allocator, &items);
        slot.key = try s.text([]const u8, key);
        try deserializeElement(s, T.Value, &slot.value, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, items.items.len, bounds, rc);
        items.items.len += 1;
        owned = false;
    }
    if (unsorted) try sortEntries(s, Out(Entry), items.items);
    try checkLength(bounds, items.items.len);
    dest.* = .{ .entries = try s.list([]const Entry, try items.toOwnedSlice(allocator)) };
}

/// Sorts the entries of a `SortedMap` read out of order by their keys, which `s` resolves; two equal keys are a repeat. Nothing
/// is freed here: on an error the caller frees every item.
fn sortEntries(s: anytype, comptime Item: type, items: []Item) error{DuplicateField}!void {
    const Sink = @TypeOf(s);
    std.sort.pdq(Item, items, s, struct {
        fn less(sink: Sink, a: Item, b: Item) bool {
            return sorted.order(sink.textOf(a.key), sink.textOf(b.key)) == .lt;
        }
    }.less);
    for (items[@min(1, items.len)..], 0..) |item, before| {
        if (sorted.order(s.textOf(items[before].key), s.textOf(item.key)) == .eq) return error.DuplicateField;
    }
}

/// The next key of a `SortedMap`: by a format that records keys for a repeat check (`nextSortedKey`), one that is not
/// recorded, since the sorted order refuses a repeat by itself.
fn nextSortedMapKey(deserializer: anytype, allocator: Allocator) anyerror!?StringToken {
    if (comptime @hasDecl(@TypeOf(deserializer.*), "nextSortedKey")) return deserializer.nextSortedKey(allocator);
    return deserializer.nextObjectField(allocator);
}

/// A struct whose fields are declared in key order, read from a deserializer that guarantees its keys ascend (`keysAscend`):
/// one walk over the fields and the input together. A key names field `f`, so every field before it that was not named is
/// absent, and is resolved at once; there are no seen flags and no pass at the end for the fields after the last key.
fn mergeStruct(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const DeserializerType = @TypeOf(deserializer.*);
    const borrowed_strings = borrowsStrings(deserializer);
    assertIntegerKeys(T, DeserializerType, comptime structHasIntegerKeys(T, info, cfg));
    try deserializer.beginObject();
    // The fields before `cursor` have a value: read, or resolved as absent.
    var cursor: usize = 0;
    errdefer inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        if (i < cursor) s.free(field_type, allocator, @field(dest.*, field_name), borrowed_strings);
    };
    while (true) {
        switch (try deserializer.nextObjectFieldIndex(T, cfg)) {
            .end => break,
            .unknown => {
                if (meta.effectiveDenyUnknownFields(T, cfg)) return unknownField(allocator, deserializer, null, diagnostics, track_diagnostics);
                try deserializer.skipValue(allocator);
            },
            .field_index => |field_index| {
                inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
                    if (field_index == i) {
                        inline for (0..i) |absent| {
                            if (absent >= cursor) {
                                try fillFieldTracked(s, T, info, cfg, allocator, dest, absent, diagnostics, track_diagnostics);
                                cursor = absent + 1;
                            }
                        }
                        try deserializeStructField(s, T, field_name, field_type, &@field(dest.*, field_name), allocator, deserializer, cfg, diagnostics, track_diagnostics, rc);
                        cursor = i + 1;
                    }
                }
            },
        }
    }
    inline for (0..info.field_names.len) |i| {
        if (i >= cursor) {
            try fillFieldTracked(s, T, info, cfg, allocator, dest, i, diagnostics, track_diagnostics);
            cursor = i + 1;
        }
    }
    try s.check(T, allocator, dest);
}

/// The extras field holds one map item, as a `Raw`, or an optional one, that is null when there is none.
fn checkExtrasField(comptime T: type, comptime info: std.builtin.Type.Struct, comptime DeserializerType: type) void {
    if (!@hasDecl(DeserializerType, "captureExtra")) {
        @compileError("format " ++ @typeName(DeserializerType) ++ " cannot collect extras: " ++ @typeName(T));
    }
    const name = comptime meta.extrasField(T).?;
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (comptime std.mem.eql(u8, field_name, name)) {
            if (comptime !isRawOrOptional(field_type)) {
                @compileError("the extras field must be a Raw or an optional Raw: " ++ @typeName(T) ++ "." ++ name);
            }
            return;
        }
    }
    @compileError("serde.extras names no field: " ++ @typeName(T) ++ "." ++ name);
}

/// Ends the extras of the struct just read and stores them in the extras field.
fn storeExtras(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    allocator: Allocator,
    deserializer: anytype,
    mark: anytype,
    result: *@TypeOf(s).Of(T),
    seen: *[info.field_names.len]bool,
) anyerror!void {
    const name = comptime meta.extrasField(T).?;
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        if (comptime std.mem.eql(u8, field_name, name)) {
            const owned = try deserializer.finishExtras(allocator, mark, isRaw(field_type));
            if (comptime isRaw(field_type)) {
                @field(result.*, field_name) = try s.bytesOf(field_type, owned.?);
            } else if (owned) |bytes| {
                s.someDest(field_type, &@field(result.*, field_name), true).* = try s.bytesOf(@typeInfo(field_type).optional.child, bytes);
            } else {
                try s.none(field_type, &@field(result.*, field_name));
            }
            seen[i] = true;
        }
    }
}

/// Reads one struct field's value under the field's optional policy.
///
/// A nested optional (`??T`) is the field whose absence differs from its null: a present field
/// reads as the inner optional, so `null` is `.{ null }` and a missing field is the outer null.
/// A plain optional with the `absent` policy refuses an explicit null.
pub fn deserializeStructField(
    s: anytype,
    comptime T: type,
    comptime field_name: []const u8,
    comptime FieldType: type,
    dest: *@TypeOf(s).Of(FieldType),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    const bounds = comptime meta.effectiveBounds(T, field_name, cfg);
    const reach = comptime memberReach(@TypeOf(deserializer.*), T, field_name, FieldType, cfg);
    if (comptime isNestedOptional(FieldType)) {
        const Inner = @typeInfo(FieldType).optional.child;
        var local: ReadLevel = .{};
        const level = enterRead(rc, &local);
        defer leaveRead(rc);
        const inner = s.someDest(FieldType, dest, level.phase == 0);
        level.phase = 1;
        try deserializeFieldValue(s, Inner, inner, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, field_name, bounds, rc);
        level.* = .{};
        return;
    }
    if (comptime @typeInfo(FieldType) == .optional and meta.effectiveOptionalPolicy(T, field_name, cfg) == .absent) {
        // An explicit null is refused where the value begins, once: a resumable read does not look again.
        var local: ReadLevel = .{};
        const level = enterRead(rc, &local);
        defer leaveRead(rc);
        if (level.phase == 0) {
            if (try deserializer.peekKind() == .null) return refuseNull(FieldType, cfg, reach, field_name, deserializer, diagnostics, track_diagnostics);
            level.phase = 1;
        }
        try deserializeFieldValue(s, FieldType, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, field_name, bounds, rc);
        level.* = .{};
        return;
    }
    try deserializeFieldValue(s, FieldType, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, field_name, bounds, rc);
}

/// Resolves fields the input did not name, after the object is fully consumed: a declared default,
/// else null for an optional, else an error. An optional with the `nullable` policy must be named. A field filled here is
/// marked in `seen`, since a default is allocated and is released with the others when a later step fails.
fn fillMissingFields(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    comptime cfg: anytype,
    allocator: Allocator,
    result: *@TypeOf(s).Of(T),
    seen: *[info.field_names.len]bool,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track: bool,
) anyerror!void {
    inline for (0..info.field_names.len) |i| {
        if (!seen[i]) {
            try fillFieldTracked(s, T, info, cfg, allocator, result, i, diagnostics, track);
            seen[i] = true;
        }
    }
}

/// The value of field `i` when the input did not name it.
pub fn fillField(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    comptime cfg: anytype,
    allocator: Allocator,
    result: *@TypeOf(s).Of(T),
    comptime i: usize,
) anyerror!void {
    const field_name = info.field_names[i];
    const field_type = info.field_types[i];
    if (info.field_attrs[i].defaultValue(field_type)) |default_value| {
        try s.fromDefault(field_type, allocator, default_value, &@field(result.*, field_name));
    } else if (@typeInfo(field_type) == .optional) {
        if (comptime !isNestedOptional(field_type) and meta.effectiveOptionalPolicy(T, field_name, cfg) == .nullable) {
            return error.MissingField;
        }
        try s.none(field_type, &@field(result.*, field_name));
    } else {
        return error.MissingField;
    }
}

fn structHasIntegerKeys(comptime T: type, comptime info: std.builtin.Type.Struct, comptime cfg: anytype) bool {
    return anyIntegerKey(T, info.field_names, cfg);
}

/// One element of an array field: read as the field's `elem` bounds say, if it has any.
pub fn deserializeElement(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    index: usize,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    const elem = comptime meta.elemBounds(bounds);
    if (comptime elem.isDefault()) return deserializeIndexedValue(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, index, rc);
    const at = startOf(deserializer, track_diagnostics);
    deserializeBounded(s, T, elem, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc) catch |err| {
        if (track_diagnostics) {
            noteFailure(T, cfg, reach, elem, deserializer, diagnostics.?, at, err);
            diagnostics.?.unwindIndex(index);
        }
        return err;
    };
}

pub fn deserializeIndexedValue(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    index: usize,
    rc: anytype,
) anyerror!void {
    const at = startOf(deserializer, track_diagnostics);
    deserializeValue(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc) catch |err| {
        if (track_diagnostics) {
            noteFailure(T, cfg, reach, .{}, deserializer, diagnostics.?, at, err);
            diagnostics.?.unwindIndex(index);
        }
        return err;
    };
}

/// Whether the field has a `max_len`.
fn hasMax(comptime bounds: meta.Bounds) bool {
    return bounds.max_len != std.math.maxInt(usize);
}

pub fn checkLength(comptime bounds: meta.Bounds, len: usize) error{LengthOutOfBounds}!void {
    if (len < bounds.min_len or len > bounds.max_len) return error.LengthOutOfBounds;
}

/// The compile error of a range on a value that is no integer.
fn assertNoRange(comptime T: type, comptime bounds: meta.Bounds) void {
    if (bounds.min != null or bounds.max != null) @compileError("`min` and `max` bound an integer, and `elem` the elements of a list: " ++ @typeName(T));
}

/// The compile error of element bounds on a value without elements.
fn assertElem(comptime T: type, comptime bounds: meta.Bounds) void {
    if (bounds.elem != null) @compileError("`elem` bounds the elements of a list: " ++ @typeName(T));
}

/// Reads a value that has bounds: a text, byte, raw or array length, or an integer range. The
/// length is checked before the memory it would take is allocated where the format states it first.
fn deserializeBounded(
    s: anytype,
    comptime T: type,
    comptime bounds: meta.Bounds,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    rc: anytype,
) anyerror!void {
    if (comptime meta.isPacked(T)) @compileError("bounds do not apply to a packed struct, which is one integer: " ++ @typeName(T));
    switch (@typeInfo(T)) {
        .optional => |info| try deserializeOptional(s, T, info, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc),
        .int => {
            if (comptime bounds.validate != null) @compileError("validate applies to a Raw field: " ++ @typeName(T));
            if (comptime bounds.min_len != 0 or hasMax(bounds)) @compileError("`min_len` and `max_len` bound a length: " ++ @typeName(T));
            comptime assertElem(T, bounds);
            try deserializeValue(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
            if (bounds.min) |min| if (dest.* < min) return error.ValueOutOfRange;
            if (bounds.max) |max| if (dest.* > max) return error.ValueOutOfRange;
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("length bounds apply to a slice: " ++ @typeName(T));
            comptime assertNoRange(T, bounds);
            if (info.child == u8) comptime assertElem(T, bounds);
            if (comptime bounds.validate != null) @compileError("validate applies to a Raw field: " ++ @typeName(T));
            try deserializePointer(s, T, info, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc);
        },
        .@"struct" => {
            if (comptime bounds.validate != null and !isRaw(T)) @compileError("validate applies to a Raw field: " ++ @typeName(T));
            comptime assertNoRange(T, bounds);
            if (comptime !isSortedMap(T)) comptime assertElem(T, bounds);
            if (T == ByteString) {
                try readByteString(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc);
            } else if (comptime isRaw(T)) {
                dest.* = try s.bytesOf(T, try readRawSlice(@TypeOf(s), T, allocator, deserializer, bounds, rc));
            } else if (comptime isSortedMap(T)) {
                try deserializeSortedMap(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc);
            } else {
                @compileError("bounds apply to text, bytes, arrays and integers: " ++ @typeName(T));
            }
        },
        else => @compileError("bounds apply to text, bytes, arrays and integers: " ++ @typeName(T)),
    }
}

/// Consumes a null before a `T` and returns true, or returns false and leaves the input alone.
fn readNullIfPresent(comptime T: type, deserializer: anytype) anyerror!bool {
    const DeserializerType = @TypeOf(deserializer.*);
    // An item of the format's own is a value, and has no kind.
    if (comptime isNative(T) and @hasDecl(DeserializerType, "atNative")) if (try deserializer.atNative()) return false;
    if (@hasDecl(DeserializerType, "readOptionalPresent")) return !try deserializer.readOptionalPresent();
    if (try deserializer.peekKind() == .null) {
        try deserializer.readNull();
        return true;
    }
    return false;
}

pub fn deserializeFieldValue(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime field_name: []const u8,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    const at = startOf(deserializer, track_diagnostics);
    deserializeBoundedOrPlain(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc) catch |err| {
        if (track_diagnostics) noteFieldFailure(T, cfg, reach, bounds, deserializer, diagnostics.?, at, err, field_name);
        return err;
    };
}

/// `noteFailure` of the value of a field, which adds the field to the path.
fn noteFieldFailure(
    comptime T: type,
    comptime cfg: anytype,
    comptime reach: Reach,
    comptime bounds: meta.Bounds,
    deserializer: anytype,
    diagnostics: *diagnostic_mod.Diagnostic,
    at: anytype,
    err: anyerror,
    comptime field_name: []const u8,
) void {
    noteFailure(T, cfg, reach, bounds, deserializer, diagnostics, at, err);
    diagnostics.unwindField(field_name);
}

/// The payload of a variant of an untagged union. It has no name on the wire, so a failure adds no path segment. A mismatch of
/// kind is not noted here: the union's own wrapper notes it with the kinds the union takes, which `noteFailure` would not do
/// if the payload had noted its own first (it keeps the first note). Any other failure (a bound, a range) is noted as a field's.
fn deserializeVariantPayload(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    const at = startOf(deserializer, track_diagnostics);
    deserializeBoundedOrPlain(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, bounds, rc) catch |err| {
        if (track_diagnostics) switch (err) {
            error.UnexpectedType, error.UnexpectedToken, error.InvalidNumber, error.UnexpectedTag => {},
            else => noteFailure(T, cfg, reach, bounds, deserializer, diagnostics.?, at, err),
        };
        return err;
    };
}

/// A value read with its bounds when it has any.
inline fn deserializeBoundedOrPlain(
    s: anytype,
    comptime T: type,
    dest: *@TypeOf(s).Of(T),
    allocator: Allocator,
    deserializer: anytype,
    comptime cfg: anytype,
    comptime reach: Reach,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track_diagnostics: bool,
    comptime bounds: meta.Bounds,
    rc: anytype,
) anyerror!void {
    if (comptime bounds.isDefault()) return deserializeValue(s, T, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
    return deserializeBounded(s, T, bounds, dest, allocator, deserializer, cfg, reach, diagnostics, track_diagnostics, rc);
}

/// Where a value starts, kept for a diagnostic: an offset when the read tracks diagnostics and the format can describe a value.
fn Start(comptime D: type, comptime track: bool) type {
    return if (track and @hasDecl(D, "valueAt")) usize else void;
}

fn startOf(deserializer: anytype, comptime track: bool) Start(@TypeOf(deserializer.*), track) {
    return if (comptime Start(@TypeOf(deserializer.*), track) == void) {} else deserializer.errorOffset();
}

/// The kinds of input value a read of `T` accepts, as a diagnostic names them.
fn expectedKinds(comptime T: type, comptime cfg: anytype, comptime D: type, comptime reach: Reach) diagnostic_mod.KindSet {
    const Set = diagnostic_mod.KindSet;
    if (hasHook(T, "zerdeDecode")) return .full;
    // A packed struct is read as its backing integer.
    const integer = if (reach.int_text) Set.initMany(&.{ .integer, .string }) else Set.initOne(.integer);
    if (meta.isPacked(T)) return integer;
    return switch (@typeInfo(T)) {
        .bool => Set.initOne(.bool),
        .int => integer,
        .float => Set.initMany(&.{ .integer, .float }),
        .optional => |info| expectedKinds(info.child, cfg, D, reach).unionWith(Set.initOne(.null)),
        .@"enum" => if (meta.effectiveEnumRepr(T, cfg) == .integer) integer else Set.initMany(&.{ .string, .integer }),
        .@"union" => |info| if (meta.unionRepr(T) == .untagged)
            untagged.plan(T, cfg, untagged.formOf(D)).expected()
        else if (unionHasIntegerKeys(T, info, cfg)) Set.initMany(&.{ .string, .object, .integer }) else Set.initMany(&.{ .string, .object }),
        .array => |info| if (info.child == u8) bytesKinds(D, reach.bytes) else Set.initOne(.array),
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) Set.initOne(.string) else Set.initOne(.array),
            .one => if (isTextLiteral(info.child)) Set.initOne(.string) else expectedKinds(info.child, cfg, D, reach),
            else => .full,
        },
        .@"struct" => |info| if (T == Timestamp)
            // A text, or a tag where the format has items of its own.
            Set.initMany(if (@hasDecl(D, "atNative")) &.{ .string, .tag } else &.{.string})
        else if (T == Uuid)
            // A text, or bytes with a tag or without one.
            Set.initMany(if (untagged.formOf(D).byte_strings) &.{ .string, .bytes, .tag } else &.{.string})
        else if (T == ByteString)
            bytesKinds(D, reach.bytes)
        else if (isRaw(T) or info.is_tuple)
            .full
        else if (meta.structRepr(T) == .array)
            Set.initMany(&.{ .array, .object })
        else
            Set.initOne(.object),
        else => .full,
    };
}

/// Bytes are a byte string where the format has one, an array where the choice of `bytes` is `list`, and text otherwise.
fn bytesKinds(comptime D: type, comptime choice: ?meta.BytesEncoding) diagnostic_mod.KindSet {
    return diagnostic_mod.KindSet.initOne(if (untagged.formOf(D).byte_strings) .bytes else if (choice == .list) .array else .string);
}

/// The integer type a value out of range was read into: `T`, or the child of an optional `T`.
fn intOf(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .int => T,
        .optional => |info| if (@typeInfo(info.child) == .int) info.child else null,
        else => null,
    };
}

/// Whether a value of `T` that a read with `reach` refuses as no number can be the text of an integer (`int_text`): `T`
/// carries it, or is an untagged union that reads a string as one.
fn readsIntegerText(comptime T: type, comptime cfg: anytype, comptime reach: Reach) bool {
    return reach.int_text or switch (@typeInfo(T)) {
        .optional => |info| readsIntegerText(info.child, cfg, reach),
        .pointer => |info| info.size == .one and readsIntegerText(info.child, cfg, reach),
        .@"union" => |info| meta.unionRepr(T) == .untagged and for (info.field_names, info.field_types) |name, Payload| {
            // A union is inside another by value only (`untagged.plan`), so no pointer is followed.
            if (meta.memberIntText(T, name, Payload, cfg) or (@typeInfo(Payload) == .@"union" and readsIntegerText(Payload, cfg, .{}))) break true;
        } else false,
        else => false,
    };
}

/// Records what a failed read of `T` that started at `at` tells: the expected and found kinds, the bounds or range, and
/// where the value starts. The innermost failure wins; outer wrappers only add path segments.
fn noteFailure(
    comptime T: type,
    comptime cfg: anytype,
    comptime reach: Reach,
    comptime bounds: meta.Bounds,
    deserializer: anytype,
    d: *diagnostic_mod.Diagnostic,
    at: anytype,
    err: anyerror,
) void {
    @branchHint(.cold);
    if (d.detail != .none or d.location.offset != null) return;
    const D = @TypeOf(deserializer.*);
    const describes = comptime @hasDecl(D, "valueAt");
    // A text that is refused as a number is reported where it starts.
    if (comptime describes and readsIntegerText(T, cfg, reach)) {
        const found = deserializer.valueAt(at);
        if (found.kind == .string) switch (err) {
            // The text is of a kind that is expected, so the kinds are named although one of them was found.
            error.InvalidNumber, error.UnexpectedType => {
                d.detail = .{ .type_mismatch = .{ .expected = comptime expectedKinds(T, cfg, D, reach), .found = .string } };
                d.location.offset = found.offset;
            },
            // The errors of a number that the switch below does not place for every integer type.
            error.IntegerOverflow, error.InvalidValue => d.location.offset = found.offset,
            else => {},
        };
    }
    switch (err) {
        error.UnexpectedType, error.UnexpectedToken, error.InvalidNumber => if (comptime describes) {
            const found = deserializer.valueAt(at);
            const kind = found.kind orelse return;
            const expected = comptime expectedKinds(T, cfg, D, reach);
            if (expected.contains(kind)) return;
            d.detail = .{ .type_mismatch = .{ .expected = expected, .found = kind } };
            d.location.offset = found.offset;
        },
        error.UnexpectedTag => if (comptime describes) {
            // Only a tag at the head of this value is its own; a strict read refuses 55799 too, which `kind` reads through.
            if (!deserializer.valueAt(at).tagged) return;
            const expected = comptime expectedKinds(T, cfg, D, reach);
            if (expected.contains(.tag)) return;
            d.detail = .{ .type_mismatch = .{ .expected = expected, .found = .tag } };
            d.location.offset = at;
        },
        error.LengthOutOfBounds => if (comptime (bounds.min_len != 0 or bounds.max_len != std.math.maxInt(usize))) {
            d.detail = .{ .length_out_of_bounds = .{ .min_len = bounds.min_len, .max_len = bounds.max_len } };
            if (comptime describes) d.location.offset = deserializer.valueAt(at).offset;
        },
        error.ValueOutOfRange => if (comptime (bounds.min != null or bounds.max != null)) {
            d.detail = .{ .value_out_of_range = comptime diagnosticRange(bounds.min, bounds.max) };
            if (comptime describes) d.location.offset = deserializer.valueAt(at).offset;
        },
        error.IntegerOverflow => if (comptime intOf(T)) |I| {
            d.detail = .{ .value_out_of_range = comptime diagnosticRange(std.math.minInt(I), std.math.maxInt(I)) };
            if (comptime describes) d.location.offset = deserializer.valueAt(at).offset;
        },
        error.InvalidEnumTag => if (comptime describes) {
            d.location.offset = deserializer.valueAt(at).offset;
        },
        else => {},
    }
}

/// The limits of a range, of a type or of a field's bounds, for a diagnostic: those that are stated, or none when an `i128` does
/// not hold one of them, since the other alone would say that a number that is too large is too small.
fn diagnosticRange(comptime min: ?comptime_int, comptime max: ?comptime_int) @FieldType(diagnostic_mod.Detail, "value_out_of_range") {
    for ([_]?comptime_int{ min, max }) |limit| {
        const stated = limit orelse continue;
        if (stated < std.math.minInt(i128) or stated > std.math.maxInt(i128)) return .{ .min = null, .max = null };
    }
    return .{ .min = if (min) |limit| limit else null, .max = if (max) |limit| limit else null };
}

/// A field with the `.absent` policy refuses null before its value is read, so it names itself in the path here.
inline fn refuseNull(
    comptime FieldType: type,
    comptime cfg: anytype,
    comptime reach: Reach,
    comptime field_name: []const u8,
    deserializer: anytype,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track: bool,
) error{UnexpectedType} {
    if (track) {
        const D = @TypeOf(deserializer.*);
        if (comptime @hasDecl(D, "valueAt")) {
            const found = deserializer.valueAt(deserializer.errorOffset());
            diagnostics.?.detail = .{ .type_mismatch = .{ .expected = comptime expectedKinds(@typeInfo(FieldType).optional.child, cfg, D, reach), .found = .null } };
            diagnostics.?.location.offset = found.offset;
        }
        diagnostics.?.unwindField(field_name);
    }
    return error.UnexpectedType;
}

inline fn duplicateField(comptime name: []const u8, diagnostics: ?*diagnostic_mod.Diagnostic, comptime track: bool) error{DuplicateField} {
    if (track) diagnostics.?.detail = .{ .duplicate_field = name };
    return error.DuplicateField;
}

/// An undeclared key under `deny_unknown_fields`; `known` is its text when the caller has it.
inline fn unknownField(allocator: Allocator, deserializer: anytype, known: ?[]const u8, diagnostics: ?*diagnostic_mod.Diagnostic, comptime track: bool) error{UnknownField} {
    if (track) {
        const d = diagnostics.?;
        d.detail = .unknown_field;
        if (known) |bytes| {
            d.setKey(bytes);
        } else if (comptime @hasDecl(@TypeOf(deserializer.*), "unknownKey")) {
            // A key that is not text (a CBOR integer key) has no text to report.
            if (deserializer.unknownKey(allocator)) |key| {
                d.setKey(key.bytes);
                key.deinit(allocator);
            } else |_| {}
        }
    }
    return error.UnknownField;
}

inline fn fillFieldTracked(
    s: anytype,
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    comptime cfg: anytype,
    allocator: Allocator,
    result: *@TypeOf(s).Of(T),
    comptime i: usize,
    diagnostics: ?*diagnostic_mod.Diagnostic,
    comptime track: bool,
) anyerror!void {
    fillField(s, T, info, cfg, allocator, result, i) catch |err| {
        if (track and err == error.MissingField) diagnostics.?.detail = .{ .missing_field = info.field_names[i] };
        return err;
    };
}

/// Index of the field whose wire key is the text `actual`.
pub fn matchStructFieldIndex(comptime T: type, comptime cfg: anytype, actual: []const u8) ?usize {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("field index matching requires a struct type");
    return matchStructFieldIndexInfo(T, info.@"struct", cfg, actual);
}

fn matchStructFieldIndexInfo(
    comptime T: type,
    comptime info: std.builtin.Type.Struct,
    comptime cfg: anytype,
    actual: []const u8,
) ?usize {
    inline for (info.field_names, 0..) |field_name, i| {
        if (comptime meta.isExtrasField(T, field_name)) continue;
        switch (comptime meta.effectiveFieldKey(T, field_name, cfg)) {
            .text => |expected| if (expected.len == actual.len and std.mem.eql(u8, actual, expected)) return i,
            .integer => {},
        }
    }

    return null;
}

/// Index of the field whose wire key is the integer `actual`.
pub fn matchStructFieldIndexInteger(comptime T: type, comptime cfg: anytype, actual: i128) ?usize {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("field index matching requires a struct type");
    inline for (info.@"struct".field_names, 0..) |field_name, i| {
        if (comptime meta.isExtrasField(T, field_name)) continue;
        switch (comptime meta.effectiveFieldKey(T, field_name, cfg)) {
            .text => {},
            .integer => |expected| if (expected == actual) return i,
        }
    }

    return null;
}

fn freeTyped(comptime T: type, allocator: Allocator, value: T) void {
    freeTypedPartial(T, allocator, value, false);
}

fn freeTypedPartial(comptime T: type, allocator: Allocator, value: T, borrowed_strings: bool) void {
    if (comptime hasHook(T, "zerdeFree")) {
        if (!borrowed_strings) value.zerdeFree(allocator);
        return;
    }
    // A wire type with hooks and no `zerdeFree` is left alone, as `docs/schema.md` says.
    if (comptime hasHook(T, "zerdeDecode") or hasHook(T, "zerdeEncode")) return;
    switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum" => {},
        .optional => {
            if (value) |child| freeTypedPartial(@TypeOf(child), allocator, child, borrowed_strings);
        },
        .array => |info| {
            if (info.child == u8) return;
            for (value) |item| freeTypedPartial(info.child, allocator, item, borrowed_strings);
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (info.child == u8) {
                    if (!borrowed_strings) allocator.free(value);
                } else {
                    for (value) |item| freeTypedPartial(info.child, allocator, item, borrowed_strings);
                    allocator.free(value);
                }
            },
            .one => {
                freeTypedPartial(info.child, allocator, value.*, borrowed_strings);
                allocator.destroy(value);
            },
            else => {},
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types, info.field_attrs) |field_name, field_type, field_attrs| {
                if (!field_attrs.@"comptime") {
                    freeTypedPartial(field_type, allocator, @field(value, field_name), borrowed_strings);
                }
            }
        },
        .@"union" => {
            switch (value) {
                inline else => |payload| freeTypedPartial(@TypeOf(payload), allocator, payload, borrowed_strings),
            }
        },
        else => {},
    }
}

fn freePartialStruct(
    s: anytype,
    comptime T: type,
    allocator: Allocator,
    result: *@TypeOf(s).Of(T),
    seen: *[@typeInfo(T).@"struct".field_names.len]bool,
    borrowed_strings: bool,
) void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        if (seen[i]) s.free(field_type, allocator, @field(result.*, field_name), borrowed_strings);
    }
}

test "the declared type alone says whether a value is never a table" {
    const Table = struct { a: u8 };
    const Pair = struct {
        a: u8,
        pub const serde = .{ .struct_repr = .array };
    };
    const Bits = packed struct { a: u8 };
    const Hooked = enum {
        a,
        pub fn zerdeEncode(_: @This(), _: anytype) !void {}
    };
    const Units = union(enum) { a, b };
    const Mixed = union(enum) { a, b: u8 };
    const Scalars = union(enum) {
        nothing,
        number: u8,
        list: []const Table,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Positions = union(enum) {
        pair: Pair,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Either = union(enum) {
        number: u8,
        table: Table,
        pub const serde = .{ .union_repr = .untagged };
    };
    inline for (.{
        bool,                         u8,    f64,     enum { a }, Bits, [2]Table, []const Table, *const u8, ?u8, ?*const [1]Table, Timestamp, ByteString,
        @import("bson.zig").ObjectId, Units, Scalars, Positions,
    }) |T| {
        try std.testing.expect(comptime neverTable(T, .write, &.{}));
        try std.testing.expect(comptime neverTable(T, .read, &.{}));
    }
    inline for (.{
        Table,                   *const Table,  ?Table, Mixed, Either, ?Either, @import("sorted.zig").SortedMap(u8), @import("value.zig").Value,
        @import("cbor.zig").Raw, struct { u8 },
    }) |T| {
        try std.testing.expect(!comptime neverTable(T, .write, &.{}));
        try std.testing.expect(!comptime neverTable(T, .read, &.{}));
    }
    try std.testing.expect(comptime neverTable(Pair, .write, &.{}));
    try std.testing.expect(!comptime neverTable(?*const Pair, .read, &.{}));
    // The hook of the other direction leaves the walk as it is.
    try std.testing.expect(!comptime neverTable(Hooked, .write, &.{}));
    try std.testing.expect(comptime neverTable(Hooked, .read, &.{}));
}

test "the declared type alone says whether every value is written with a null" {
    const Nothing = union(enum) {
        nothing,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Nested = union(enum) {
        inner: Nothing,
        pub const serde = .{ .union_repr = .untagged };
    };
    const OrNumber = union(enum) {
        nothing,
        number: u8,
        pub const serde = .{ .union_repr = .untagged };
    };
    const Pair = struct {
        a: u8,
        b: Nothing,
        pub const serde = .{ .struct_repr = .array };
    };
    // A read of a map takes the default of an absent member.
    const Defaulted = struct {
        b: Nothing = .nothing,
        pub const serde = .{ .struct_repr = .array };
    };
    inline for (.{ Nothing, Nested, *const Nothing, [2]Nothing, Pair, Defaulted }) |T| try std.testing.expect(comptime takesOnlyNull(T, .write, &.{}));
    try std.testing.expect(comptime takesOnlyNull(Pair, .read, &.{}));
    try std.testing.expect(!comptime takesOnlyNull(Defaulted, .read, &.{}));
    inline for (.{ OrNumber, union(enum) { nothing }, *const OrNumber, [0]Nothing, []const Nothing, ?u8, struct { b: Nothing }, u8 }) |T| {
        try std.testing.expect(!comptime takesOnlyNull(T, .write, &.{}));
    }
}
