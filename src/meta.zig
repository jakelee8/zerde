//! Compile-time serde metadata helpers.
//!
//! This module merges call-site config with optional `pub const serde = ...`
//! declarations on user types and computes the final field naming policy.

const std = @import("std");
const typed = @import("typed.zig");
const reflect = @import("reflect.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const Uuid = @import("uuid.zig").Uuid;

/// Global rename strategies understood by the typed layer.
pub const FieldCase = enum {
    unchanged,
    snake_case,
    camelCase,
    PascalCase,
    kebab_case,
};

/// The order struct fields are written in.
///
/// Reading accepts fields in any order whatever this says.
pub const FieldOrder = enum {
    /// Source declaration order.
    declaration,
    /// Shorter wire name first, then bytewise. For text keys this is the order of RFC 8949 §4.2.1
    /// (bytewise order of the encoded keys) and of the length-first ordering in §4.2.3. It is
    /// defined for text keys only: an integer key is a compile error here.
    length_first,
    /// Bytewise order of the wire names. For ASCII names this is the order of RFC 8785 (JSON
    /// Canonicalization Scheme), which sorts by UTF-16 code unit. Text keys only.
    bytewise,
    /// Bytewise order of each key's encoded form, which is RFC 8949 §4.2.1 for any mix of text and
    /// integer keys. Needs a format that defines `encodeKey`; CBOR does.
    encoded_key,
    /// Order of the wire names by UTF-16 code unit (`utf16Order`), which is RFC 8785 (JSON
    /// Canonicalization Scheme) for any text. Text keys only. A canonical JSON write uses it.
    utf16,
};

/// How two UTF-8 keys order by their UTF-16 code units, as RFC 8785 §3.2.3 sorts the keys of an object, for valid UTF-8.
///
/// UTF-8 byte order is code point order, which is UTF-16 order except in one case: a code point from U+10000 up
/// (lead byte `0xF0` to `0xF4`, a surrogate pair in UTF-16) sorts before one from U+E000 to U+FFFF (lead byte `0xEE` or
/// `0xEF`), because a surrogate is below U+E000. So the comparison is bytewise, with a lead byte `0xF0` to `0xF4` ranked
/// between `0xED` and `0xEE`. Where the first byte that differs is not a lead byte, both characters have the same lead
/// byte and the same block, and the two orders agree. A key that is a prefix of the other sorts first.
pub fn utf16Order(a: []const u8, b: []const u8) std.math.Order {
    const common = @min(a.len, b.len);
    var at: usize = 0;
    while (at < common) : (at += 1) {
        if (a[at] != b[at]) return std.math.order(utf16Rank(a[at]), utf16Rank(b[at]));
    }
    return std.math.order(a.len, b.len);
}

/// The place of a byte of UTF-8 in `utf16Order`: its value, with `0xF0` to `0xF4` between `0xED` and `0xEE`.
pub fn utf16Rank(byte: u8) u16 {
    if (byte >= 0xF0 and byte <= 0xF4) return @as(u16, 0xED * 16 + 1) + (byte - 0xF0);
    return @as(u16, byte) * 16;
}

/// A struct field's wire key: its name, or an integer for a format whose maps allow integer keys.
pub const FieldKey = union(enum) {
    text: []const u8,
    integer: i128,
};

/// How an optional struct field treats an absent field and an explicit null.
pub const OptionalPolicy = enum {
    /// Absent and null both read as null; null is written, or the field is omitted when the call
    /// asks to omit null fields.
    lenient,
    /// The field must be present, and may be null: a null is always written and an absent field is
    /// `error.MissingField`.
    nullable,
    /// The field may be absent but not null: a null is never written and an explicit null is
    /// `error.UnexpectedType`.
    absent,
};

/// How an enum is written. Reading takes the name or the number for `.name`, and only the number for
/// `.integer`.
pub const EnumRepr = enum { name, integer };

/// How a tagged union is written. `.external` is the variant's name, or a one-entry map of name and payload. `.untagged` writes
/// the payload alone and reads the variant from the kind of the value in the input (`untagged.zig`). A property of the type
/// (`pub const serde = .{ .union_repr = .untagged }`), never of a call.
pub const UnionRepr = enum { external, untagged };

/// The representation `T` declares.
pub fn unionRepr(comptime T: type) UnionRepr {
    if (comptime serdeHasField(T, "union_repr")) return @field(T.serde, "union_repr");
    return .external;
}

/// The compile errors of an untagged union: the options that name variants (its variants have no names on the wire).
pub fn checkUnionRepr(comptime T: type) void {
    comptime {
        if (unionRepr(T) != .untagged) return;
        if (serdeHasField(T, "rename_all")) @compileError("an untagged union has no variant names, so rename_all has no meaning: " ++ @typeName(T));
        for (@typeInfo(T).@"union".field_names) |name| {
            for ([_][]const u8{ "rename", "key" }) |option| {
                if (fieldOverrideHas(T.serde, name, option)) @compileError("an untagged union has no variant names, so `" ++ option ++ "` of `" ++ name ++ "` has no meaning: " ++ @typeName(T));
            }
        }
    }
}

/// The struct field that collects the members the type does not declare, named by `serde.extras`
/// (a string): `pub const serde = .{ .extras = "rest" }`. Null when the type has none.
pub fn extrasField(comptime T: type) ?[]const u8 {
    if (comptime serdeHasField(T, "extras")) return @field(T.serde, "extras");
    return null;
}

/// Whether `name` is `T`'s extras field, which is not a member of the wire form.
pub fn isExtrasField(comptime T: type, comptime name: []const u8) bool {
    const extras = comptime extrasField(T) orelse return false;
    return std.mem.eql(u8, extras, name);
}

/// A field's bounds, from the field overrides `min_len`, `max_len` (text, bytes, raw and array
/// length) and `min`, `max` (integer range). The reader checks them; the writer does not, since a
/// sender does not re-validate its own output.
pub const Bounds = struct {
    min_len: usize = 0,
    max_len: usize = std.math.maxInt(usize),
    /// A range is of the field's own integer type, so these hold one of any width.
    min: ?comptime_int = null,
    max: ?comptime_int = null,
    /// The bounds of each element of an array field (`.elem = .{ .max_len = 1024 }`), which may
    /// have an `elem` of its own for an array of arrays.
    elem: ?*const Bounds = null,
    /// For a `Raw` field: a function that checks the item (`fn (allocator, bytes) !void`), run after
    /// the read has checked it and its length, with the item's own bytes. Its error is the read's.
    validate: ?*const fn (std.mem.Allocator, []const u8) anyerror!void = null,
    /// For a `Raw` field with a `validate`: the most bytes the validator allocates for one item. A read runs the validator on a block of
    /// this size (so one that needs more fails with `error.OutOfMemory`) and gives the block back after the call. A wire read
    /// (`wire.decode`, `wire.Resumable`) must state it, for any validator: `0` for one that allocates nothing.
    validate_bytes: ?usize = null,

    pub fn isDefault(comptime self: Bounds) bool {
        return self.min_len == 0 and self.max_len == std.math.maxInt(usize) and self.min == null and self.max == null and self.elem == null and self.validate == null;
    }
};

/// The bounds of an item of a list, and of a value of a sorted map, whose own bounds are `bounds`: its `elem`.
pub fn elemBounds(comptime bounds: Bounds) Bounds {
    return if (bounds.elem) |elem| elem.* else .{};
}

/// The most bytes of a `Raw` item that a read takes, or null for no bound: its `max_len` and the limit of the read's config
/// that holds for the item as a whole. A resumable read holds the item as it holds a string, to `max_string_len`. A whole
/// read applies that one to each string inside the item and not to the item, which only `max_input_bytes` holds. So the size
/// of a read and the read itself take it from here.
pub fn rawLimit(resumable: bool, max_len: ?u64, max_string_len: ?u64, max_input_bytes: ?u64) ?u64 {
    const whole = if (resumable) max_string_len else max_input_bytes;
    const own = max_len orelse return whole;
    return if (whole) |limit| @min(own, limit) else own;
}

// ---- structs by position ------------------------------------------------------------------------------------------

/// How a struct is written. `.map` is a map of its members' keys. `.array` is an array of its fields in declaration order, and
/// is read from such an array, or from a map with its names; a strict read takes the array only. A property of the type
/// (`pub const serde = .{ .struct_repr = .array }`), never of a call. The binary format writes every struct by position.
pub const StructRepr = enum { map, array };

/// The representation struct `T` declares, with the compile errors of a struct by position; `.map` for any other type.
pub fn structRepr(comptime T: type) StructRepr {
    if (@typeInfo(T) != .@"struct") return .map;
    if (comptime !serdeHasField(T, "struct_repr")) return .map;
    const repr: StructRepr = T.serde.struct_repr;
    if (repr == .array) comptime checkByPosition(T);
    return repr;
}

/// What a struct by position cannot state: an array holds every field, in declaration order, under no key, so nothing there
/// is left out, added, reordered or numbered, and an absent field cannot be told from a null. A call's options of these
/// kinds reach many types and do not apply to this one.
fn checkByPosition(comptime T: type) void {
    const info = @typeInfo(T).@"struct";
    for ([_][]const u8{ "omit_null_fields", "extras", "field_order", "declared_in_order" }) |option| {
        if (serdeHasField(T, option)) @compileError("a struct by position is an array of its fields in declaration order, so `" ++ option ++ "` has no meaning: " ++ @typeName(T));
    }
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (attrs.@"comptime") @compileError("comptime struct fields are not supported: " ++ @typeName(T) ++ "." ++ name);
        if (typed.isNestedOptional(FieldType)) {
            @compileError("an array cannot tell an absent field from null, so a struct by position has no nested optional: " ++ @typeName(T) ++ "." ++ name);
        }
        if (fieldOverrideHas(T.serde, name, "key")) @compileError("a struct by position has no keys: " ++ @typeName(T) ++ "." ++ name);
        if (fieldOverrideHas(T.serde, name, "optional")) {
            if (@as(OptionalPolicy, fieldOverride(T.serde, name, "optional")) == .absent) {
                @compileError("an array cannot tell an absent field from null, so a field of a struct by position is never absent: " ++ @typeName(T) ++ "." ++ name);
            }
        }
    }
}

/// The most bytes of the text that a read takes for an integer of type `T` under `int_text`: 64 more than the decimal digits
/// of its largest magnitude, a sign counted in the 64.
pub fn intTextMax(comptime T: type) usize {
    return decimalDigits(T) + 64;
}

/// The decimal digits of the largest magnitude of the integer type `T`.
pub fn decimalDigits(comptime T: type) usize {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const info = @typeInfo(T).int;
        const largest = if (info.signedness == .signed) -std.math.minInt(T) else std.math.maxInt(T);
        return std.fmt.comptimePrint("{d}", .{largest}).len;
    }
}

// ---- packed structs -----------------------------------------------------------------------------------------------

/// A `packed struct` is a scalar on the wire of every format: its backing integer (`PackedInt`), as an enum is its number
/// under `enum_repr = .integer`. Hooks win: a walk tests its hook before it asks this.
pub fn isPacked(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.layout == .@"packed",
        else => false,
    };
}

/// Whether the width of `T` depends on the target: `usize`, `isize` and the C integer types. A wire integer never is, and
/// neither is the backing integer of a packed struct that goes on the wire.
pub fn isTargetSized(comptime T: type) bool {
    return T == usize or T == isize or T == c_short or T == c_ushort or T == c_int or T == c_uint or
        T == c_long or T == c_ulong or T == c_longlong or T == c_ulonglong or T == c_char;
}

/// The backing integer of packed struct `T`.
pub fn PackedInt(comptime T: type) type {
    return @typeInfo(T).@"struct".backing_integer.?;
}

/// The compile errors of a packed struct that is written as its integer, over each field of it and of each packed struct
/// nested in it. Its serde options are `checkConfig`'s.
pub fn checkPacked(comptime T: type) void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        switch (@typeInfo(FieldType)) {
            .@"union" => @compileError("a packed union has no checked form, since its members are views of the same bits and the bits may name no value of one of them: " ++ @typeName(T) ++ "." ++ name),
            .int => if (isTargetSized(FieldType)) {
                @compileError("a packed struct on the wire is the same integer on every target, so no field is usize, isize or a C integer type: " ++ @typeName(T) ++ "." ++ name);
            },
            .@"enum" => |enum_info| if (isTargetSized(enum_info.tag_type)) {
                @compileError("a packed struct on the wire is the same integer on every target, so no field is an enum of usize, isize or a C integer type: " ++ @typeName(T) ++ "." ++ name);
            },
            .@"struct" => if (isPacked(FieldType)) checkPacked(FieldType),
            else => {},
        }
    }
}

/// The backing integer of `value`: its bits, as they are.
pub fn packedToInt(comptime T: type, value: T) PackedInt(T) {
    comptime checkPacked(T);
    return @bitCast(value);
}

/// The packed struct whose bits are `int`, or `error.InvalidValue` for a bit pattern the type does not define: a set bit of a
/// field named `_`, a field of an exhaustive enum type whose bits name no tag, and the same in a nested packed struct. A field
/// of an integer, float, bool or non-exhaustive enum type defines every pattern.
pub fn packedFromInt(comptime T: type, int: PackedInt(T)) error{InvalidValue}!T {
    comptime checkPacked(T);
    if (!bitsDefined(T, @bitCast(int))) return error.InvalidValue;
    // `@bitCast`, since `@backingInt` and `@fromBackingInt` refuse a packed struct whose backing integer is inferred.
    return @bitCast(int);
}

fn bitsDefined(comptime T: type, bits: @Int(.unsigned, @bitSizeOf(T))) bool {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        const width = @bitSizeOf(FieldType);
        if (width != 0) {
            const field_bits: @Int(.unsigned, width) = @truncate(bits >> @bitOffsetOf(T, name));
            if (comptime std.mem.eql(u8, name, "_")) {
                if (field_bits != 0) return false;
            } else switch (@typeInfo(FieldType)) {
                .@"enum" => |enum_info| if (enum_info.mode == .exhaustive) {
                    if (std.enums.fromInt(FieldType, @as(enum_info.tag_type, @bitCast(field_bits))) == null) return false;
                },
                .@"struct" => if (isPacked(FieldType)) {
                    if (!bitsDefined(FieldType, field_bits)) return false;
                },
                else => {},
            }
        }
    }
    return true;
}

/// A format's field order: the order it uses when neither the call site nor the type names one,
/// and whether it requires that order. A deterministic encoding requires its order, so asking such
/// a format for another order is a compile error instead of output that only looks deterministic.
pub const FieldOrderPolicy = struct {
    default: FieldOrder = .declaration,
    required: bool = false,
};

/// How a byte string (`[N]u8`, `ByteString`) is written where the format has no byte type, which is JSON. There is no default.
/// A read with an encoding takes a list of integers too, unless `deny_byte_lists` is stated; a read with `.list` takes a list only.
pub const BytesEncoding = enum {
    /// A string holding the raw bytes. A write refuses bytes that are not UTF-8.
    string,
    /// Padded standard base64 (RFC 4648 §4), as JSON Schema's `contentEncoding: base64`. A read takes either alphabet, with or
    /// without padding.
    base64,
    /// Unpadded URL-safe base64 (RFC 4648 §5), as JOSE (RFC 7515) and URL path segments use. A read is that of `.base64`.
    base64url,
    /// An array of integers.
    list,
    /// The text of a UUID, for a `[16]u8` alone: lowercase in a write, digits of either case in a read (`Uuid.parse`).
    uuid,
};

/// `choice`, which reaches the bytes in a `T`. The compile error of one that does not fit them names `what`, which holds them.
pub fn fittingBytes(comptime choice: BytesEncoding, comptime T: type, comptime what: []const u8) BytesEncoding {
    const Bytes = optionPlace(.bytes, T, .{}).?.type;
    if (choice == .uuid and (@typeInfo(Bytes) != .array or @typeInfo(Bytes).array.len != 16)) {
        @compileError(what ++ " takes `bytes = .uuid`, which fits a `[16]u8` and not a " ++ @typeName(Bytes));
    }
    return choice;
}

/// The compile error of a writer that has bytes of any length and is given `.uuid`.
pub fn uuidWithoutLength() noreturn {
    @compileError("`bytes = .uuid` fits a `[16]u8` of a schema, and this writer takes bytes of any length: choose .string, .base64, .base64url or .list");
}

/// The choice of `bytes` that the call states.
pub fn callBytes(comptime cfg: anytype) ?BytesEncoding {
    if (comptime cfgHasField(cfg, "bytes")) return cfg.bytes;
    return null;
}

/// The choice of `bytes` that the container `T` states, else the call's.
pub fn typeBytes(comptime T: type, comptime cfg: anytype) ?BytesEncoding {
    if (comptime serdeHasField(T, "bytes")) {
        if (@as(?BytesEncoding, T.serde.bytes)) |stated| return stated;
    }
    return callBytes(cfg);
}

/// An option of a field that goes down from it, through optionals and pointers to one value, to the values it applies to. For
/// the items of a list or an array and the values of a sorted map it goes in `.elem`. The call's word for a field comes before
/// the type's.
pub const Option = enum {
    /// How a byte string is carried (`BytesEncoding`).
    bytes,
    /// An integer as the text of its digits (`bool`).
    int_text,
};

/// What the option states.
fn OptionValue(comptime option: Option) type {
    return switch (option) {
        .bytes => BytesEncoding,
        .int_text => bool,
    };
}

/// Whether the option applies to a value of type `T` itself. `int_text` applies to what is written as one integer: an integer,
/// a packed struct, and an enum that the call writes as its number. A hook writes its own form.
fn takesOption(comptime option: Option, comptime T: type, comptime cfg: anytype) bool {
    return switch (option) {
        .bytes => switch (@typeInfo(T)) {
            .array => |info| info.child == u8,
            else => T == typed.ByteString,
        },
        .int_text => !typed.hasHook(T, "zerdeEncode") and !typed.hasHook(T, "zerdeDecode") and switch (@typeInfo(T)) {
            .int => true,
            .@"enum" => effectiveEnumRepr(T, cfg) == .integer,
            else => isPacked(T),
        },
    };
}

/// The `option` that reaches the field or variant `name` of `T`, whose type `Member` has values it applies to (`optionDepth`):
/// the option of the field by the call, then by the type, then what holds for the type as a whole, which for `bytes` is the
/// choice of the type, then the call's.
pub fn memberOption(comptime option: Option, comptime T: type, comptime name: []const u8, comptime Member: type, comptime cfg: anytype) ?OptionValue(option) {
    const depth = optionDepth(option, Member, cfg).?;
    if (fieldOption(option, cfg, name, depth)) |stated| return stated;
    if (comptime @hasDecl(T, "serde")) {
        if (fieldOption(option, T.serde, name, depth)) |stated| return stated;
    }
    return switch (option) {
        .bytes => typeBytes(T, cfg),
        // A field states it, and nothing as a whole.
        .int_text => null,
    };
}

/// Whether the option `int_text` reaches the integers of the field or variant `name` of `T`, whose type is `Member`.
pub fn memberIntText(comptime T: type, comptime name: []const u8, comptime Member: type, comptime cfg: anytype) bool {
    if (optionDepth(.int_text, Member, cfg) == null) return false;
    return memberOption(.int_text, T, name, Member, cfg) orelse false;
}

fn fieldOption(comptime option: Option, comptime container: anytype, comptime name: []const u8, comptime depth: usize) ?OptionValue(option) {
    if (!comptime cfgHasField(container, "fields")) return null;
    if (!comptime hasField(@TypeOf(container.fields), name)) return null;
    return elemOption(option, @field(container.fields, name), depth);
}

/// The `option` of a field's options, `depth` `elem`s down.
fn elemOption(comptime option: Option, comptime options: anytype, comptime depth: usize) ?OptionValue(option) {
    if (depth == 0) {
        if (comptime hasField(@TypeOf(options), @tagName(option))) return @field(options, @tagName(option));
        return null;
    }
    if (comptime !hasField(@TypeOf(options), "elem")) return null;
    return elemOption(option, options.elem, depth - 1);
}

/// How many lists and sorted maps lie between a value of type `T` and the values that `option` applies to, which is how many
/// `elem` deep the option of a field goes: null when `T` holds none before the next struct or union.
pub fn optionDepth(comptime option: Option, comptime T: type, comptime cfg: anytype) ?usize {
    return if (optionPlace(option, T, cfg)) |found| found.depth else null;
}

/// The values in a `T` that an option applies to: their type, and the lists and sorted maps around them.
const OptionPlace = struct { type: type, depth: usize };

/// The place of the values that `option` applies to in a `T`, through optionals and pointers. The pointer of a string literal is
/// text (`typed.isTextLiteral`).
fn optionPlace(comptime option: Option, comptime T: type, comptime cfg: anytype) ?OptionPlace {
    if (takesOption(option, T, cfg)) return .{ .type = T, .depth = 0 };
    const Inner = switch (@typeInfo(T)) {
        .optional => |info| return optionPlace(option, info.child, cfg),
        .array => |info| if (info.child == u8) return null else info.child,
        .pointer => |info| switch (info.size) {
            .one => return if (typed.isTextLiteral(info.child)) null else optionPlace(option, info.child, cfg),
            .slice => if (info.child == u8) return null else info.child,
            else => return null,
        },
        .@"struct" => if (typed.isSortedMap(T)) T.Value else return null,
        else => return null,
    };
    const found = optionPlace(option, Inner, cfg) orelse return null;
    return .{ .type = found.type, .depth = found.depth + 1 };
}

/// Cross-format serde policy. Individual formats can add their own config on top.
pub const SerdeConfig = struct {
    rename_all: FieldCase = .unchanged,
    omit_null_fields: bool = false,
    deny_unknown_fields: bool = false,
    /// Field order on write. Null lets the format choose (`FieldOrderPolicy.default`).
    field_order: ?FieldOrder = null,
    /// The fields are declared in the encoded-key order of a format that has one (CBOR): a compile error names the first that
    /// is not, and a strict read of the type is a merge walk over the fields in declaration order.
    declared_in_order: bool = false,
    /// How byte strings are written and read where the format has no byte type (`BytesEncoding`). The choice of a type and of
    /// a field comes before the call's.
    bytes: ?BytesEncoding = null,
    /// A null for a list, a `SortedMap` or a `ByteString` that is not optional is `error.UnexpectedType`, where a read takes
    /// it as empty. A type states it for its fields or payloads, through optionals, arrays, lists and sorted maps, up to the
    /// next struct or union; a call states it for every type it reads.
    deny_null_lists: bool = false,
    /// A list of integers for a byte field (`[N]u8`, `ByteString`) is `error.UnexpectedType`, where a read takes it as the bytes.
    /// It reaches as far as `deny_null_lists` does. A read of a field whose choice of `bytes` is `.list` is then a compile error.
    deny_byte_lists: bool = false,
};

pub const JsonConfig = SerdeConfig;

/// Returns whether a comptime-visible struct type exposes a field named `name`.
pub fn hasField(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            inline for (info.field_names) |field_name| {
                if (std.mem.eql(u8, field_name, name)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

// ---- options that do nothing ----------------------------------------------------------------------------------------

/// The options of a type's `serde`. A call takes them too, except those of a type only (`type_only`), as a policy for whatever
/// it reaches, used or not; what its `fields` names, it has to find.
const serde_options = [_][]const u8{ "rename_all", "omit_null_fields", "deny_unknown_fields", "deny_null_lists", "deny_byte_lists", "field_order", "declared_in_order", "enum_repr", "union_repr", "struct_repr", "bytes", "fields", "extras" };

/// The options that say what one type is, which no call states.
const type_only = [_][]const u8{ "union_repr", "struct_repr", "extras" };

/// Which options each kind of type has. A type states no other, and a packed struct, which is one integer, states none.
const kind_options = .{
    .@"struct" = [_][]const u8{ "rename_all", "omit_null_fields", "deny_unknown_fields", "deny_null_lists", "deny_byte_lists", "field_order", "declared_in_order", "struct_repr", "bytes", "fields", "extras" },
    .@"union" = [_][]const u8{ "rename_all", "deny_null_lists", "deny_byte_lists", "union_repr", "bytes", "fields" },
    .@"enum" = [_][]const u8{"enum_repr"},
};

/// Whether the type `T`, which declares a `serde`, has the option `option`: by its kind (`kind_options`), and `bytes` also by
/// an encode hook, whose encoder takes the choice.
fn hasOption(comptime T: type, comptime option: []const u8) bool {
    if (typed.hasHook(T, "zerdeEncode") and std.mem.eql(u8, option, "bytes")) return true;
    return switch (@typeInfo(T)) {
        .@"struct" => !isPacked(T) and contains(&kind_options.@"struct", option),
        .@"union" => contains(&kind_options.@"union", option),
        .@"enum" => contains(&kind_options.@"enum", option),
        else => false,
    };
}

fn kindName(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => if (isPacked(T)) "a packed struct" else "this struct",
        .@"union" => "a union",
        .@"enum" => "an enum",
        else => "this type",
    };
}

/// The options of a field in `serde.fields`; the elements of a list (`elem`) take those that bound a value, `bytes` and
/// `int_text`.
const elem_options = [_][]const u8{ "min_len", "max_len", "min", "max", "validate", "validate_bytes", "bytes", "int_text", "elem" };
const field_options = [_][]const u8{ "rename", "key", "optional" } ++ elem_options;

/// Refuses, when it is compiled, an option that no code would look at: a misspelled name, or a field that the type does not
/// have. It covers the `serde` of every type that `T` reaches and the config of the call, so a limit is never dropped in silence.
/// `direction` is `.read` or `.write`, whose hook replaces the walk.
pub fn checkConfig(comptime T: type, comptime cfg: anytype, comptime direction: reflect.Hooks) void {
    comptime {
        @setEvalBranchQuota(10_000_000);
        const types = reachable(T, direction);
        for (types) |Reached| {
            if (!hasSerde(Reached)) continue;
            for (fieldNames(@TypeOf(Reached.serde))) |option| {
                if (!contains(&serde_options, option)) @compileError("`" ++ option ++ "` is not a serde option: " ++ @typeName(Reached));
                if (!hasOption(Reached, option)) @compileError("`" ++ option ++ "` is no option of " ++ kindName(Reached) ++ ": " ++ @typeName(Reached));
            }
            if (!serdeHasField(Reached, "fields")) continue;
            for (fieldNames(@TypeOf(Reached.serde.fields))) |name| {
                const FieldOf = memberType(Reached, name) orelse
                    @compileError("serde.fields names `" ++ name ++ "`, which is no field of: " ++ @typeName(Reached));
                const options = @TypeOf(@field(Reached.serde.fields, name));
                checkFieldOptions(Reached, options);
                for (std.enums.values(Option)) |option| checkOption(option, Reached, name, FieldOf, @field(Reached.serde.fields, name), cfg);
                if (hasField(options, "optional") and @typeInfo(FieldOf) != .optional) {
                    @compileError("`optional` applies to an optional field: " ++ @typeName(Reached));
                }
            }
        }
        for (fieldNames(@TypeOf(cfg))) |option| {
            if (!contains(&serde_options, option)) @compileError("`" ++ option ++ "` is not a serde option: " ++ @typeName(T));
            if (contains(&type_only, option)) @compileError("`" ++ option ++ "` is an option of a type, not of a call: " ++ @typeName(T));
        }
        if (!cfgHasField(cfg, "fields")) return;
        for (fieldNames(@TypeOf(cfg.fields))) |name| {
            var found = false;
            var found_optional = false;
            for (types) |Reached| {
                const FieldOf = memberType(Reached, name) orelse continue;
                found = true;
                if (@typeInfo(FieldOf) == .optional) found_optional = true;
                for (std.enums.values(Option)) |option| checkOption(option, Reached, name, FieldOf, @field(cfg.fields, name), cfg);
            }
            if (!found) @compileError("serde.fields of this call names `" ++ name ++ "`, which no type it reaches has: " ++ @typeName(T));
            const options = @TypeOf(@field(cfg.fields, name));
            checkFieldOptions(T, options);
            if (hasField(options, "optional") and !found_optional) @compileError("`optional` applies to an optional field: " ++ @typeName(T));
        }
    }
}

/// An option of the field `name` of `T` is where the values it applies to are, `elem`s down, and a choice of `bytes` fits them.
fn checkOption(comptime option: Option, comptime T: type, comptime name: []const u8, comptime Member: type, comptime options: anytype, comptime cfg: anytype) void {
    var Level = @TypeOf(options);
    var depth: usize = 0;
    while (true) {
        if (hasField(Level, @tagName(option)) and optionDepth(option, Member, cfg) != depth) {
            const places = switch (option) {
                .bytes => "`bytes` applies to `[N]u8`, `ByteString` and an optional of one",
                .int_text => "`int_text` applies to an integer, a packed struct, an enum that is written as its number and an optional of one",
            };
            @compileError(places ++ ", and goes in `.elem` for the items of a list and the values of a sorted map: " ++
                @typeName(T) ++ "." ++ name);
        }
        if (!hasField(Level, "elem")) break;
        Level = @FieldType(Level, "elem");
        depth += 1;
    }
    if (option != .bytes) return;
    const place = optionDepth(option, Member, cfg) orelse return;
    if (elemOption(option, options, place)) |choice| _ = fittingBytes(choice, Member, "`" ++ name ++ "` of " ++ @typeName(T));
}

/// The options of one field, down through its `elem`.
fn checkFieldOptions(comptime T: type, comptime Options: type) void {
    var Level = Options;
    var allowed: []const []const u8 = &field_options;
    while (true) {
        // It states every option, and holds its `elem` by pointer: `mergedBounds` reads what a struct literal states.
        if (Level == Bounds) @compileError("the options of a field are a struct literal, not a `Bounds` value: " ++ @typeName(T));
        for (fieldNames(Level)) |option| {
            if (!contains(allowed, option)) @compileError("`" ++ option ++ "` is not an option of a field: " ++ @typeName(T));
        }
        if (!hasField(Level, "elem")) return;
        Level = @FieldType(Level, "elem");
        allowed = &elem_options;
    }
}

/// Refuses, when it is compiled, a format option that `Config` does not have, and in its `limits` one that `Limits` does not
/// have or a `max_depth` above its default; `extra` names the options a function reads besides.
pub fn checkOptions(comptime Config: type, comptime cfg: anytype, comptime extra: []const []const u8) void {
    comptime {
        @setEvalBranchQuota(100_000);
        for (fieldNames(@TypeOf(cfg))) |option| {
            if (!hasField(Config, option) and !contains(extra, option)) {
                @compileError("`" ++ option ++ "` is not an option of: " ++ @typeName(Config));
            }
        }
        if (!hasField(@TypeOf(cfg), "limits")) return;
        for (fieldNames(@TypeOf(cfg.limits))) |name| {
            if (!hasField(Limits, name)) @compileError("`" ++ name ++ "` is not a limit of: " ++ @typeName(Limits));
        }
        if (limitOf(cfg, "max_depth") > (Limits{}).max_depth) {
            @compileError(std.fmt.comptimePrint("max_depth is at most {d}, the depth of the container stacks", .{(Limits{}).max_depth}));
        }
    }
}

// ---- limits of a read ----------------------------------------------------------------------------------------------

/// The most containers a reader holds open, which its stack has room for: the default of `Limits.max_depth` and the most a
/// call may state.
pub const max_nesting = (Limits{}).max_depth;

/// What a read takes at most. Each `ReadConfig` has them as `limits`, and each holds in every format:
/// `.{ .limits = .{ .max_depth = 8 } }`. A limit that a config does not name has its default.
pub const Limits = struct {
    /// Most bytes of input that a read from a reader, or of a stream in chunks, takes. `json.canonicalizeWith` applies it
    /// to the input it is given, and `wire.decode` does when its config names it; a slice given to a `parseSlice` call is
    /// in memory already and is not measured.
    max_input_bytes: usize = 16 * 1024 * 1024,
    /// Most containers open at once, at most the default, which the container stacks have room for.
    max_depth: usize = 128,
    /// Most items in the whole input: every value, containers included, and every key.
    max_items: usize = std.math.maxInt(usize),
    /// Longest text, key or byte string in bytes, as decoded.
    max_string_len: usize = std.math.maxInt(usize),
};

/// Whether a read config of type `Config` names the limit `name` in its `limits`.
pub fn namesLimit(comptime Config: type, comptime name: []const u8) bool {
    return comptime hasField(Config, "limits") and hasField(@FieldType(Config, "limits"), name);
}

/// The limit `name` of `cfg`: what it names, else the default of `Limits`.
pub inline fn limitOf(cfg: anytype, comptime name: []const u8) usize {
    if (comptime namesLimit(@TypeOf(cfg), name)) return @field(cfg.limits, name);
    return @field(Limits{}, name);
}

/// A limit that a reader holds only where its config names it, so that a read that does not is compiled with the default.
pub fn Held(comptime Config: type, comptime name: []const u8) type {
    return struct {
        pub const named = namesLimit(Config, name);
        value: if (named) usize else void,

        pub inline fn of(cfg: Config) @This() {
            return .{ .value = if (comptime named) @field(cfg.limits, name) else {} };
        }

        pub inline fn get(self: @This()) usize {
            if (comptime named) return self.value;
            return @field(Limits{}, name);
        }

        /// Puts back `count` items that are about to be taken again.
        pub inline fn give(self: *@This(), count: usize) void {
            comptime std.debug.assert(std.mem.eql(u8, name, "max_items"));
            if (comptime named) self.value += count;
        }

        /// Takes `count` items from those that are left of `max_items`.
        pub inline fn take(self: *@This(), count: usize) error{TooManyItems}!void {
            comptime std.debug.assert(std.mem.eql(u8, name, "max_items"));
            if (comptime !named) return;
            if (count > self.value) return error.TooManyItems;
            self.value -= count;
        }
    };
}

/// Whether the walk treats the struct `T` as one value and not by its fields: a packed struct, a `Raw`, a `ByteString`, a
/// `Timestamp`, a `Uuid` or a format's own item.
pub fn isOneValue(comptime T: type) bool {
    return isPacked(T) or typed.isRaw(T) or T == typed.ByteString or T == Timestamp or T == Uuid or typed.isNativeItem(T);
}

/// Every type a walk of `T` in the direction of `hooks` can come to, `T` first (`reflect.inside`).
pub fn reachable(comptime T: type, comptime hooks: reflect.Hooks) []const type {
    var types: []const type = &.{T};
    var at: usize = 0;
    while (at < types.len) : (at += 1) {
        for (reflect.inside(types[at], hooks)) |inner| {
            for (types) |Known| {
                if (Known == inner.type) break;
            } else types = types ++ &[_]type{inner.type};
        }
    }
    return types;
}

fn hasSerde(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "serde"),
        else => false,
    };
}

/// The type of the field or variant `name` of `T`, or null when it has none.
fn memberType(comptime T: type, comptime name: []const u8) ?type {
    switch (@typeInfo(T)) {
        // A sorted map is a map of its keys: `entries` is no member of it.
        .@"struct" => |info| if (!isOneValue(T) and !typed.isSortedMap(T) and !info.is_tuple and hasField(T, name)) return @FieldType(T, name),
        .@"union" => |info| if (contains(info.field_names, name)) return @FieldType(T, name),
        else => {},
    }
    return null;
}

fn fieldNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_names,
        else => @compileError("a config is a struct literal, not: " ++ @typeName(T)),
    };
}

fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

fn cfgHasField(comptime cfg: anytype, comptime name: []const u8) bool {
    return hasField(@TypeOf(cfg), name);
}

fn serdeHasField(comptime T: type, comptime name: []const u8) bool {
    return @hasDecl(T, "serde") and hasField(@TypeOf(T.serde), name);
}

/// The options that `container`'s `fields` states for a field, `.{}` for none.
fn fieldAttrs(comptime container: anytype, comptime field_name: []const u8) if (hasFieldAttrs(@TypeOf(container), field_name)) @TypeOf(@field(@field(container, "fields"), field_name)) else @TypeOf(.{}) {
    return if (comptime hasFieldAttrs(@TypeOf(container), field_name)) @field(@field(container, "fields"), field_name) else .{};
}

fn hasFieldAttrs(comptime Container: type, comptime field_name: []const u8) bool {
    return hasField(Container, "fields") and hasField(@FieldType(Container, "fields"), field_name);
}

fn fieldOverrideHas(comptime container: anytype, comptime field_name: []const u8, comptime option: []const u8) bool {
    if (!comptime cfgHasField(container, "fields")) return false;
    const fields = @field(container, "fields");
    if (!comptime hasField(@TypeOf(fields), field_name)) return false;
    const field_cfg = @field(fields, field_name);
    return comptime hasField(@TypeOf(field_cfg), option);
}

fn fieldOverride(comptime container: anytype, comptime field_name: []const u8, comptime option: []const u8) @TypeOf(@field(@field(@field(container, "fields"), field_name), option)) {
    return @field(@field(@field(container, "fields"), field_name), option);
}

/// Per-type `rename_all` wins over call-site defaults.
pub fn effectiveRenameAll(comptime T: type, comptime cfg: anytype) FieldCase {
    if (comptime serdeHasField(T, "rename_all")) return @field(T.serde, "rename_all");
    if (comptime cfgHasField(cfg, "rename_all")) return @field(cfg, "rename_all");
    return .unchanged;
}

/// A policy option the call site sets wins over the type's `serde`, so one call can change it without editing the type; `default` when neither sets it.
fn callSiteFirst(comptime Value: type, comptime T: type, comptime cfg: anytype, comptime name: []const u8, comptime default: Value) Value {
    if (comptime cfgHasField(cfg, name)) return @field(cfg, name);
    if (comptime serdeHasField(T, name)) return @field(T.serde, name);
    return default;
}

/// Call-site omission policy wins so one call can suppress nulls without editing the type.
pub fn effectiveOmitNullFields(comptime T: type, comptime cfg: anytype) bool {
    return callSiteFirst(bool, T, cfg, "omit_null_fields", false);
}

/// Whether a read refuses a null for a list, sorted map or byte string that the struct or union `T` holds.
pub fn effectiveDenyNullLists(comptime T: type, comptime cfg: anytype) bool {
    return callSiteFirst(bool, T, cfg, "deny_null_lists", false);
}

/// `effectiveDenyNullLists` of a value that no struct or union holds: the call's.
pub fn callDenyNullLists(comptime cfg: anytype) bool {
    if (comptime cfgHasField(cfg, "deny_null_lists")) return cfg.deny_null_lists;
    return false;
}

/// Whether a read refuses a list of integers for a byte field that the struct or union `T` holds.
pub fn effectiveDenyByteLists(comptime T: type, comptime cfg: anytype) bool {
    return callSiteFirst(bool, T, cfg, "deny_byte_lists", false);
}

/// `effectiveDenyByteLists` of a value that no struct or union holds: the call's.
pub fn callDenyByteLists(comptime cfg: anytype) bool {
    if (comptime cfgHasField(cfg, "deny_byte_lists")) return cfg.deny_byte_lists;
    return false;
}

/// Call-site unknown-field policy wins for the same reason as null omission.
pub fn effectiveDenyUnknownFields(comptime T: type, comptime cfg: anytype) bool {
    return callSiteFirst(bool, T, cfg, "deny_unknown_fields", false);
}

/// Whether the type declares its fields in the encoded-key order of the format it is used with (`SerdeConfig.declared_in_order`).
/// A struct by position has no keys in an order.
pub fn effectiveDeclaredInOrder(comptime T: type, comptime cfg: anytype) bool {
    if (comptime structRepr(T) == .array) return false;
    return callSiteFirst(bool, T, cfg, "declared_in_order", false);
}

/// Call-site `enum_repr` wins over the type's, as the other write policies do.
pub fn effectiveEnumRepr(comptime T: type, comptime cfg: anytype) EnumRepr {
    return callSiteFirst(EnumRepr, T, cfg, "enum_repr", .name);
}

/// Field order precedence is: call site, then the type's `serde`, then the format's default.
///
/// A format that requires its order rejects any other at compile time.
pub fn effectiveFieldOrder(comptime T: type, comptime cfg: anytype, comptime policy: FieldOrderPolicy) FieldOrder {
    // The place of a field in the array is what names it.
    if (comptime structRepr(T) == .array) return .declaration;
    const from_call: ?FieldOrder = comptime if (cfgHasField(cfg, "field_order")) @field(cfg, "field_order") else null;
    const from_type: ?FieldOrder = comptime if (serdeHasField(T, "field_order")) @field(T.serde, "field_order") else null;
    const order: FieldOrder = if (from_call) |call| call else if (from_type) |declared| declared else policy.default;
    if (policy.required and order != policy.default) {
        @compileError("this format writes fields in " ++ @tagName(policy.default) ++ " order; " ++ @typeName(T) ++
            " asks for " ++ @tagName(order));
    }
    return order;
}

/// Field name precedence is: call-site field override, type field override, then rename_all.
pub fn effectiveFieldName(comptime T: type, comptime field_name: []const u8, comptime cfg: anytype) []const u8 {
    if (comptime fieldOverrideHas(cfg, field_name, "rename")) {
        return validName(field_name, fieldOverride(cfg, field_name, "rename"));
    }

    if (comptime @hasDecl(T, "serde") and fieldOverrideHas(T.serde, field_name, "rename")) {
        return validName(field_name, fieldOverride(T.serde, field_name, "rename"));
    }

    return applyCase(field_name, effectiveRenameAll(T, cfg));
}

/// A wire name is text in every format, and the readers skip validating a key that equals a declared
/// name; both hold only if a declared name is UTF-8, so an invalid `rename` is a compile error.
fn validName(comptime field_name: []const u8, comptime name: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(name)) @compileError("the wire name of field `" ++ field_name ++ "` is not valid UTF-8");
    return name;
}

/// A field's wire key. A field override `.key = <integer>` makes it an integer key; otherwise the
/// key is the name `effectiveFieldName` gives. The call site wins over the type at each step.
pub fn effectiveFieldKey(comptime T: type, comptime field_name: []const u8, comptime cfg: anytype) FieldKey {
    @setEvalBranchQuota(20_000);
    // A struct by position has no integer keys: its type cannot state one, and the call's does not apply.
    if (comptime fieldOverrideHas(cfg, field_name, "key") and structRepr(T) != .array) return .{ .integer = fieldOverride(cfg, field_name, "key") };
    if (comptime fieldOverrideHas(cfg, field_name, "rename")) return .{ .text = validName(field_name, fieldOverride(cfg, field_name, "rename")) };
    if (comptime @hasDecl(T, "serde") and fieldOverrideHas(T.serde, field_name, "key")) {
        return .{ .integer = fieldOverride(T.serde, field_name, "key") };
    }
    return .{ .text = effectiveFieldName(T, field_name, cfg) };
}

/// A field's bounds: each of `min_len`, `max_len`, `min`, `max`, `validate` and `validate_bytes` from the call site's field
/// override, else the type's. So is each of them in `elem`, and in every `elem` below it.
pub fn effectiveBounds(comptime T: type, comptime field_name: []const u8, comptime cfg: anytype) Bounds {
    @setEvalBranchQuota(20_000);
    const own = if (comptime @hasDecl(T, "serde")) fieldAttrs(T.serde, field_name) else .{};
    return comptime mergedBounds(fieldAttrs(cfg, field_name), own);
}

/// The options of a field's bounds that are plain values; `elem` holds bounds of its own.
const bound_options = .{ "min_len", "max_len", "min", "max", "validate", "validate_bytes" };

/// The bounds that two struct literals state, as `.{ .max_len = 8, .elem = .{ .min = 0 } }`: each option from `call`, else
/// from `own`. An `elem` that bounds nothing, such as one that states only `bytes`, is no `elem`.
fn mergedBounds(comptime call: anytype, comptime own: anytype) Bounds {
    var bounds: Bounds = .{};
    inline for (bound_options) |option| {
        if (comptime hasField(@TypeOf(call), option)) {
            @field(bounds, option) = @field(call, option);
        } else if (comptime hasField(@TypeOf(own), option)) {
            @field(bounds, option) = @field(own, option);
        }
    }
    if (comptime hasField(@TypeOf(call), "elem") or hasField(@TypeOf(own), "elem")) {
        const elem = comptime mergedBounds(
            if (hasField(@TypeOf(call), "elem")) call.elem else .{},
            if (hasField(@TypeOf(own), "elem")) own.elem else .{},
        );
        if (comptime !elem.isDefault()) bounds.elem = &elem;
    }
    return bounds;
}

/// A field's `optional` policy, from a field override: the call site, then the type. Lenient by default.
pub fn effectiveOptionalPolicy(comptime T: type, comptime field_name: []const u8, comptime cfg: anytype) OptionalPolicy {
    @setEvalBranchQuota(20_000);
    if (comptime fieldOverrideHas(cfg, field_name, "optional")) {
        const stated: OptionalPolicy = fieldOverride(cfg, field_name, "optional");
        // A field of a struct by position is never absent, whatever a call says.
        if (comptime stated != .absent or structRepr(T) != .array) return stated;
    }
    if (comptime @hasDecl(T, "serde") and fieldOverrideHas(T.serde, field_name, "optional")) {
        return fieldOverride(T.serde, field_name, "optional");
    }
    return .lenient;
}

/// Converts a source field name to the requested wire-format case at comptime.
pub fn applyCase(comptime name: []const u8, comptime style: FieldCase) []const u8 {
    if (style == .unchanged) return name;

    return comptime blk: {
        var buffer: [name.len * 2 + 1]u8 = undefined;
        var out_len: usize = 0;
        var word_index: usize = 0;
        var in_word = false;
        var i: usize = 0;

        while (i < name.len) : (i += 1) {
            const c = name[i];
            if (isSeparator(c)) {
                in_word = false;
                continue;
            }

            // Detect transitions like `firstName`, `HTTPServer`, or `field_name`.
            const boundary = isBoundary(name, i);
            if (boundary) {
                switch (style) {
                    .snake_case => {
                        buffer[out_len] = '_';
                        out_len += 1;
                    },
                    .kebab_case => {
                        buffer[out_len] = '-';
                        out_len += 1;
                    },
                    else => {},
                }
                in_word = false;
            }

            const normalized = switch (style) {
                .snake_case, .kebab_case => std.ascii.toLower(c),
                .camelCase => if (word_index == 0)
                    std.ascii.toLower(c)
                else if (!in_word)
                    std.ascii.toUpper(c)
                else
                    std.ascii.toLower(c),
                .PascalCase => if (!in_word)
                    std.ascii.toUpper(c)
                else
                    std.ascii.toLower(c),
                .unchanged => c,
            };

            buffer[out_len] = normalized;
            out_len += 1;

            if (!in_word) word_index += 1;
            in_word = true;
        }

        var exact: [out_len]u8 = undefined;
        @memcpy(&exact, buffer[0..out_len]);
        const final = exact;
        break :blk &final;
    };
}

fn isSeparator(c: u8) bool {
    return c == '_' or c == '-' or c == ' ';
}

fn isBoundary(comptime name: []const u8, comptime i: usize) bool {
    if (i == 0) return false;

    const c = name[i];
    const prev = name[i - 1];

    if (isSeparator(prev)) return true;
    if (isSeparator(c)) return false;

    if (std.ascii.isUpper(c) and (std.ascii.isLower(prev) or std.ascii.isDigit(prev))) return true;

    if (std.ascii.isUpper(c) and std.ascii.isUpper(prev) and i + 1 < name.len and std.ascii.isLower(name[i + 1])) {
        return true;
    }

    return false;
}

test "case conversion" {
    try std.testing.expectEqualStrings("first_name", applyCase("firstName", .snake_case));
    try std.testing.expectEqualStrings("firstName", applyCase("first_name", .camelCase));
    try std.testing.expectEqualStrings("FirstName", applyCase("first_name", .PascalCase));
    try std.testing.expectEqualStrings("http_server", applyCase("HTTPServer", .snake_case));
    try std.testing.expectEqualStrings("http-server", applyCase("HTTPServer", .kebab_case));
}

fn utf16Units(allocator: std.mem.Allocator, text: []const u8) ![]u16 {
    return std.unicode.utf8ToUtf16LeAlloc(allocator, text);
}

fn referenceOrder(allocator: std.mem.Allocator, a: []const u8, b: []const u8) !std.math.Order {
    const x = try utf16Units(allocator, a);
    defer allocator.free(x);
    const y = try utf16Units(allocator, b);
    defer allocator.free(y);
    return std.mem.order(u16, x, y);
}

test "utf16Order agrees with a comparison of UTF-16 code units" {
    const allocator = std.testing.allocator;
    // One code point from each region: ASCII, two-byte, the BMP below and above the surrogates, and supplementary.
    const points = [_]u21{ 0, 'a', 'b', 0x7f, 0x80, 0xf6, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xfb33, 0xfffd, 0xffff, 0x10000, 0x1f600, 0x10ffff };
    var texts: std.ArrayList([]u8) = .empty;
    defer {
        for (texts.items) |text| allocator.free(text);
        texts.deinit(allocator);
    }
    for (points) |first| {
        var buffer: [8]u8 = undefined;
        const one = try allocator.dupe(u8, buffer[0..try std.unicode.utf8Encode(first, &buffer)]);
        try texts.append(allocator, one);
        for (points) |second| {
            const length: usize = try std.unicode.utf8Encode(first, &buffer);
            const more: usize = try std.unicode.utf8Encode(second, buffer[length..]);
            try texts.append(allocator, try allocator.dupe(u8, buffer[0 .. length + more]));
        }
    }
    for (texts.items) |a| {
        for (texts.items) |b| {
            try std.testing.expectEqual(try referenceOrder(allocator, a, b), utf16Order(a, b));
        }
    }
}
