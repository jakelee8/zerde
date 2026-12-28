//! Reflection over the types the typed layer reads and writes: what a generator needs to know about
//! a schema type to emit its declarations, its grammar or a printer, without walking `@typeInfo` and
//! re-deriving the typed layer's rules (renames, integer keys, optional policies, bounds, extras,
//! hooks) itself.
//!
//! Everything here is comptime. A description is shallow: a field or variant carries its Zig `type`
//! and a `Kind`, and a generator describes that type in turn, so recursive types need no care. Each
//! function takes the same `cfg` the read or write takes (`.{}` for none), because call-site field
//! overrides and `rename_all` change what the wire form is.

const std = @import("std");
const meta = @import("meta.zig");
const typed = @import("typed.zig");
const untagged = @import("untagged.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const Uuid = @import("uuid.zig").Uuid;
const diagnostic = @import("diagnostic.zig");

/// What a type is on the wire, at the level a generator branches on.
pub const Kind = enum {
    /// `bool`.
    bool,
    /// An integer type; see `intRange`.
    int,
    /// A float type.
    float,
    /// `[]const u8`, and `*const [N:0]u8` (a string literal's type, of exactly N bytes): a text string.
    text,
    /// `zerde.ByteString`: a variable-length byte string.
    byte_string,
    /// `[N]u8`: a byte string of exactly N bytes.
    byte_array,
    /// a `Raw`: an item kept as its bytes.
    raw,
    /// An item of one format's own, such as `bson.ObjectId`.
    native,
    /// `zerde.Timestamp`: an instant, in the format's form for a time or as RFC 3339 text.
    timestamp,
    /// `zerde.Uuid`: 16 bytes, in the format's form for a UUID or as its text.
    uuid,
    /// `?T`, and `??T` as a struct field (see `FieldInfo.nested_optional`).
    optional,
    /// `[N]T`.
    array,
    /// `[]const T`, an array of any length.
    list,
    /// `*const T`: written as `T`.
    pointer,
    /// An `enum`; see `enumInfo`.
    @"enum",
    /// A struct; see `fields`.
    @"struct",
    /// A `zerde.SortedMap(V)`: a map of text keys to `V`, its `Value`.
    sorted_map,
    /// A `packed struct`: one integer, its backing integer (`backing`), whatever its fields are.
    @"packed",
    /// A tagged union; see `variants`.
    @"union",
    /// A type with a `zerdeDecode` or `zerdeEncode` hook: its wire form is its own.
    hook,
    /// `void`, the payload of a variant that has none.
    none,
};

/// The kind of `T`.
pub fn kindOf(comptime T: type) Kind {
    @setEvalBranchQuota(1_000_000);
    if (comptime hasAnyHook(T)) return .hook;
    return switch (@typeInfo(T)) {
        .bool => .bool,
        .int, .comptime_int => .int,
        .float, .comptime_float => .float,
        .void => .none,
        .optional => .optional,
        .@"enum" => .@"enum",
        .@"union" => .@"union",
        .array => |info| if (info.child == u8) .byte_array else .array,
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) .text else .list,
            .one => if (typed.isTextLiteral(info.child)) .text else .pointer,
            else => .pointer,
        },
        .@"struct" => if (typed.isNativeItem(T)) .native else if (T == Timestamp) .timestamp else if (T == Uuid) .uuid else if (T == typed.ByteString) .byte_string else if (typed.isRaw(T)) .raw else if (meta.isPacked(T)) .@"packed" else if (typed.isSortedMap(T)) .sorted_map else .@"struct",
        else => @compileError("zerde has no wire form for " ++ @typeName(T)),
    };
}

fn hasAnyHook(comptime T: type) bool {
    return typed.hasHook(T, "zerdeDecode") or typed.hasHook(T, "zerdeEncode");
}

// ---- what a type holds ----------------------------------------------------------------------------------------------

/// Which hooks end a walk of a type: that of a read (`zerdeDecode`), that of a write (`zerdeEncode`), or either. A type may
/// declare one alone, and is walked as usual in the other direction.
pub const Hooks = enum { read, write, either };

/// What a value inside another one is to it: an item of a list or an array, a field of a struct, the payload of a variant, the
/// key or the value of a sorted map, or the target of an optional or a pointer.
pub const Role = enum { item, field, payload, key, value, target };

pub const Inner = struct {
    type: type,
    role: Role,
    /// The name of a field or a variant, and `key` or `value` of a sorted map's entry; empty for any other.
    name: []const u8 = "",
    /// The extras field of a struct, which is not a member of its wire form.
    extras: bool = false,
};

/// The type and the role of each value inside a value of `T`. A value that the walks treat as one (a text, bytes, a packed
/// struct, a `Raw`, a `Timestamp`, a `Uuid`, a format's own item) holds none, and so does a type with a hook that `hooks` names. A
/// variant without payload holds none. It takes no config.
pub fn inside(comptime T: type, comptime hooks: Hooks) []const Inner {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (hooks != .write and typed.hasHook(T, "zerdeDecode")) return &.{};
        if (hooks != .read and typed.hasHook(T, "zerdeEncode")) return &.{};
        switch (@typeInfo(T)) {
            .optional => |info| return &.{.{ .type = info.child, .role = .target }},
            .array => |info| return if (info.child == u8) &.{} else &.{.{ .type = info.child, .role = .item }},
            .pointer => |info| {
                if (info.size == .slice) return if (info.child == u8) &.{} else &.{.{ .type = info.child, .role = .item }};
                if (typed.isTextLiteral(info.child)) return &.{};
                return &.{.{ .type = info.child, .role = .target }};
            },
            .@"struct" => |info| {
                if (meta.isOneValue(T)) return &.{};
                if (typed.isSortedMap(T)) {
                    return &.{ .{ .type = []const u8, .role = .key, .name = "key" }, .{ .type = T.Value, .role = .value, .name = "value" } };
                }
                var out: [info.field_names.len]Inner = undefined;
                for (info.field_names, info.field_types, 0..) |name, FieldType, index| {
                    out[index] = .{ .type = FieldType, .role = .field, .name = name, .extras = meta.isExtrasField(T, name) };
                }
                const final = out;
                return &final;
            },
            .@"union" => |info| {
                var out: []const Inner = &.{};
                for (info.field_names, info.field_types) |name, PayloadType| {
                    if (PayloadType != void) out = out ++ &[_]Inner{.{ .type = PayloadType, .role = .payload, .name = name }};
                }
                return out;
            },
            else => return &.{},
        }
    }
}

pub const Child = struct {
    type: type,
    role: Role,
    name: []const u8,
    bounds: meta.Bounds,
};

/// `inside(T, .either)` with the bounds that a value of `T` whose own are `bounds` gives each value, and without the extras
/// field. The items of a list and the values of a sorted map have the `.elem` bounds, a field and a payload their own (`cfg`
/// as a read takes it), the target of an optional those of the optional, and a key none.
pub fn children(comptime T: type, comptime bounds: meta.Bounds, comptime cfg: anytype) []const Child {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const Child = &.{};
        for (inside(T, .either)) |inner| {
            if (inner.extras) continue;
            const of: meta.Bounds = switch (inner.role) {
                .item, .value => meta.elemBounds(bounds),
                .field, .payload => meta.effectiveBounds(T, inner.name, cfg),
                .target => if (@typeInfo(T) == .optional) bounds else .{},
                .key => .{},
            };
            out = out ++ &[_]Child{.{ .type = inner.type, .role = inner.role, .name = inner.name, .bounds = of }};
        }
        return out;
    }
}

/// The levels of nesting a value of `T` opens: 1 for a list, an array, a struct, a sorted map and a tagged union with a
/// payload, which are containers on the wire, and 0 for any other.
pub fn levels(comptime T: type) u1 {
    return comptime switch (kindOf(T)) {
        .list, .array, .@"struct", .sorted_map => 1,
        .@"union" => if (meta.unionRepr(T) != .untagged and inside(T, .either).len != 0) 1 else 0,
        else => 0,
    };
}

/// One member of a struct as it is on the wire.
pub const FieldInfo = struct {
    /// The Zig field name.
    name: []const u8,
    /// The wire key: its name after `rename_all` and `rename`, or the integer `key`.
    wire: meta.FieldKey,
    type: type,
    kind: Kind,
    bounds: meta.Bounds,
    /// The integers of the field are carried as text in a format that takes the choice (`int_text`), at the depth of `.elem`
    /// where the type holds them.
    int_text: bool,
    /// How an optional field treats an absent member and an explicit null.
    optional: meta.OptionalPolicy,
    /// `??T`: absent and null are different values.
    nested_optional: bool,
    /// The field has a default, which fills it when the input does not name it. See `defaultOf`.
    has_default: bool,
    /// The field collects the members the type does not declare (`serde.extras`); it is not a member.
    extras: bool,
};

/// The fields of struct `T` in declaration order, extras included and marked.
pub fn fields(comptime T: type, comptime cfg: anytype) []const FieldInfo {
    comptime {
        const info = switch (@typeInfo(T)) {
            .@"struct" => |s| s,
            else => @compileError("fields needs a struct: " ++ @typeName(T)),
        };
        if (meta.isPacked(T)) @compileError("a packed struct is one integer and has no members: " ++ @typeName(T));
        if (typed.isSortedMap(T)) @compileError("a sorted map is a map of its keys and has no members: " ++ @typeName(T));
        var out: [info.field_names.len]FieldInfo = undefined;
        for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, index| {
            out[index] = .{
                .name = name,
                .wire = meta.effectiveFieldKey(T, name, cfg),
                .type = FieldType,
                .kind = kindOf(FieldType),
                .bounds = meta.effectiveBounds(T, name, cfg),
                .int_text = meta.memberIntText(T, name, FieldType, cfg),
                .optional = meta.effectiveOptionalPolicy(T, name, cfg),
                .nested_optional = typed.isNestedOptional(FieldType),
                .has_default = attrs.defaultValue(FieldType) != null,
                .extras = meta.isExtrasField(T, name),
            };
        }
        const final = out;
        return &final;
    }
}

/// The default of field `name` of `T`, or null when it has none.
pub fn defaultOf(comptime T: type, comptime name: []const u8) ?@FieldType(T, name) {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |field_name, FieldType, attrs| {
        if (comptime std.mem.eql(u8, field_name, name)) return attrs.defaultValue(FieldType);
    }
    @compileError(@typeName(T) ++ " has no field " ++ name);
}

/// The indexes into `fields(T, cfg)` of the members a write of `T` emits, in the order it emits
/// them for `Format` (a format module such as `zerde.cbor`) and `format_cfg` (the write config, for
/// example `.{ .deterministic = true }`). The extras field is left out.
pub fn writeOrder(comptime T: type, comptime Format: type, comptime cfg: anytype, comptime format_cfg: anytype) []const usize {
    comptime {
        const info = @typeInfo(T).@"struct";
        const policy = if (@hasDecl(Format, "fieldOrderPolicy")) Format.fieldOrderPolicy(format_cfg) else meta.FieldOrderPolicy{};
        const order = typed.structFieldOrder(T, Format, info, cfg, policy);
        var out: [order.len]usize = undefined;
        var count: usize = 0;
        for (order) |index| {
            if (meta.isExtrasField(T, info.field_names[index])) continue;
            out[count] = index;
            count += 1;
        }
        const final = out[0..count].*;
        return &final;
    }
}

/// How struct `T` is written: `.map`, a map of its members, or `.array`, an array of its fields in declaration order
/// (`serde.struct_repr`), which the binary format writes of every struct. For a struct by position `fields(T, cfg).wire` is the
/// name a read takes in a map.
pub fn structRepr(comptime T: type) meta.StructRepr {
    if (@typeInfo(T) != .@"struct") @compileError("structRepr needs a struct: " ++ @typeName(T));
    if (comptime meta.isPacked(T)) @compileError("a packed struct is one integer and has no members: " ++ @typeName(T));
    return comptime meta.structRepr(T);
}

/// How union `T` is written: `.external` (a variant's name, or a map of name and payload) or `.untagged` (the payload alone, the
/// variant chosen by the kind of the value; see `variantKinds`). For an untagged union `variants(T, cfg).wire` names nothing on
/// the wire.
pub fn unionRepr(comptime T: type) meta.UnionRepr {
    if (@typeInfo(T) != .@"union") @compileError("unionRepr needs a union: " ++ @typeName(T));
    return meta.unionRepr(T);
}

/// The kinds of value each variant of untagged union `T` takes in `Format` (a format module such as `zerde.json`), in
/// declaration order, as a read of that format picks a variant by them: CBOR, BSON and MessagePack have a byte-string kind;
/// MessagePack writes an enum as its number, so there every enum in name form takes string and integer; JSON has bytes as a
/// string, or as an array where the choice of `bytes` is `list`; TOML, YAML and ZON have them as a string. A compile error where
/// the union could not be compiled for a read of `Format`.
/// The kinds are the kinds of token: a number goes to the integer variant when it is written as an integer that the variant's
/// type holds, and to the float variant otherwise, so a reader that dispatches on these sets alone sends `2.0` to the float
/// variant but cannot tell that `300` is a float for a `u8`. A non-exhaustive enum in name form takes two kinds, string and
/// integer, since a value without a name is written as its number.
pub fn variantKinds(comptime Format: type, comptime T: type, comptime cfg: anytype) []const diagnostic.KindSet {
    if (@typeInfo(Format) != .@"struct" or !@hasDecl(Format, "sliceDeserializer")) @compileError("variantKinds needs a format, such as zerde.json: " ++ @typeName(Format));
    if (@hasDecl(Format, "has_no_names")) @compileError("an untagged union goes by the kind of a value, which this format does not state: " ++ @typeName(Format));
    if (comptime meta.unionRepr(T) != .untagged) @compileError("variantKinds needs an untagged union (`serde.union_repr = .untagged`): " ++ @typeName(T));
    return untagged.plan(T, cfg, untagged.formOf(Format)).kinds;
}

/// One variant of a tagged union.
pub const VariantInfo = struct {
    name: []const u8,
    /// How the variant is named on the wire: its name, or an integer `key`. Nothing on the wire for an untagged union.
    wire: meta.FieldKey,
    /// The payload type; `void` for a variant that is only its key.
    type: type,
    kind: Kind,
    /// The bounds of the payload (`serde.fields.<variant>`), applied as a field's are.
    bounds: meta.Bounds,
    /// As `FieldInfo.int_text`, of the payload.
    int_text: bool,
};

/// The variants of tagged union `T`.
pub fn variants(comptime T: type, comptime cfg: anytype) []const VariantInfo {
    comptime {
        const info = switch (@typeInfo(T)) {
            .@"union" => |u| u,
            else => @compileError("variants needs a union: " ++ @typeName(T)),
        };
        var out: [info.field_names.len]VariantInfo = undefined;
        for (info.field_names, info.field_types, 0..) |name, PayloadType, index| {
            out[index] = .{
                .name = name,
                .wire = meta.effectiveFieldKey(T, name, cfg),
                .type = PayloadType,
                .kind = kindOf(PayloadType),
                .bounds = meta.effectiveBounds(T, name, cfg),
                .int_text = meta.memberIntText(T, name, PayloadType, cfg),
            };
        }
        const final = out;
        return &final;
    }
}

/// One value of an enum. Its number is a `comptime_int`, which holds that of any tag type.
pub const EnumValue = struct { name: []const u8, value: comptime_int };

pub const EnumInfo = struct {
    /// How a write carries it: the name, or the number (`enum_repr`).
    repr: meta.EnumRepr,
    values: []const EnumValue,
};

pub fn enumInfo(comptime T: type, comptime cfg: anytype) EnumInfo {
    comptime {
        const info = switch (@typeInfo(T)) {
            .@"enum" => |e| e,
            else => @compileError("enumInfo needs an enum: " ++ @typeName(T)),
        };
        var out: [info.field_names.len]EnumValue = undefined;
        for (info.field_names, info.field_values, 0..) |name, value, index| {
            out[index] = .{ .name = name, .value = value };
        }
        const final = out;
        return .{ .repr = meta.effectiveEnumRepr(T, cfg), .values = &final };
    }
}

/// The smallest and largest value of integer type `T`.
pub fn intRange(comptime T: type) struct { min: comptime_int, max: comptime_int } {
    return .{ .min = std.math.minInt(T), .max = std.math.maxInt(T) };
}

/// The integer a packed struct is on the wire (kind `.@"packed"`).
pub fn backing(comptime T: type) type {
    if (!meta.isPacked(T)) @compileError("backing needs a packed struct: " ++ @typeName(T));
    return meta.PackedInt(T);
}

/// The type a `[N]T` or `[]const T` or `?T` or `*const T` holds.
pub fn childOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .array => |info| info.child,
        .pointer => |info| info.child,
        .optional => |info| info.child,
        else => @compileError(@typeName(T) ++ " has no element type"),
    };
}
