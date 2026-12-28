//! Unions chosen by the kind of the value (`serde.union_repr = .untagged`).
//!
//! An untagged union is written as its payload alone, and read by looking at the kind of the next value: null, bool, integer,
//! float, string, bytes, array or object (`diagnostic.Kind` without `.tag`). Each kind belongs to at most one variant, which
//! this file checks when the type is compiled, so a read never tries one variant after another: it peeks, picks, reads. That
//! is what lets the resumable read, which cannot go back over chunks it has taken, read such a union.
//!
//! The kind of a number is the kind of its token: an integer token is an integer and a float token is a float, in JSON (a
//! fraction or an exponent makes a float: `2` is an integer, `2.0` and `1e2` are floats, `-0` is an integer) and in CBOR
//! (major type 7 is a float). It is not decided by the value, so `2` and `2.0` go to different variants, and a float variant
//! writes a float token (`Serializer.emitFloatAsFloat`). A union with both an integer and a float variant sends each token to
//! its own, with one exception: an integer token that the integer variant's type cannot hold (`300` for a `u8`, `-1` for a
//! `u32`, `100000000000000000000` for an `i64`) goes to the float variant. That decision looks at the range of the type
//! alone (`Plan.integer_type`): an enum or a bounded integer (`.max`) still refuses a value of its own type that it does not
//! take. A union with one of the number variants sends every number token to it, which then reads it as a plain field of its
//! type would (a float takes an integer token; an integer takes a whole JSON number, and refuses a float in CBOR).
//!
//! What a format supplies: its `Form`, a `form` declaration of its namespace that its reader and writer types repeat (without
//! one a format is a text format that has bytes as text, such as TOML and YAML); a deserializer's `peekIntegerFits(T)`, used
//! only when the union has both number variants; optionally a serializer's `emitFloatAsFloat`, for a format whose float text
//! can read back as an integer token (JSON, ZON); and for a format whose two empty containers are one text (ZON), a
//! deserializer's `peekEmptyContainer`.
//! A format without names (it declares `has_no_names`) has no untagged union: its input states no kind.

const meta = @import("meta.zig");
const typed = @import("typed.zig");
const diagnostic = @import("diagnostic.zig");
const Timestamp = @import("timestamp.zig").Timestamp;
const Uuid = @import("uuid.zig").Uuid;

pub const Kind = diagnostic.Kind;
pub const KindSet = diagnostic.KindSet;

const value_kind_count = @typeInfo(typed.ValueKind).@"enum".field_names.len;

/// The facts about a format that a schema's wire form depends on.
pub const Form = struct {
    /// Bytes are a kind of their own, apart from text.
    byte_strings: bool = false,
    /// The format has no byte type and no one form for bytes, so the serde option `bytes` chooses it.
    bytes_choice: bool = false,
    /// The format can carry an integer as the text of its digits, so the serde option `int_text` applies to it.
    int_text_choice: bool = false,
    /// An empty list and an empty object are one text.
    empty_list_is_empty_object: bool = false,
    /// An enum in name form is written as its number all the same.
    enums_are_numbers: bool = false,
};

/// The `Form` of a format, or of its serializer or deserializer type.
pub fn formOf(comptime F: type) Form {
    return if (@hasDecl(F, "form")) F.form else .{};
}

/// What an untagged union does with the kinds of value.
pub const Plan = struct {
    /// The kinds each variant takes, in declaration order.
    kinds: []const KindSet,
    /// Every kind some variant takes.
    taken: KindSet,
    /// The variant that takes each `typed.ValueKind`; the number slot is unused (see `integer` and `float`).
    by_value: [value_kind_count]?usize,
    /// The variants of kind integer and float.
    integer: ?usize,
    float: ?usize,
    /// The integer type that the integer variant is read through (see `integerCarrier`); null without an integer variant.
    integer_type: ?type,

    /// The kinds a read accepts at the union, as a diagnostic names them: a float variant also takes an integer token.
    pub fn expected(comptime self: Plan) KindSet {
        var set = self.taken;
        if (self.float != null) set.insert(.integer);
        return set;
    }
};

/// The plan of union `T` in a format of the form `form`, or a compile error: a variant whose payload has no kind, two variants
/// that take one kind, or a list variant and an object variant where the format cannot tell their empty values apart.
pub fn plan(comptime T: type, comptime cfg: anytype, comptime form: Form) Plan {
    comptime {
        @setEvalBranchQuota(100_000);
        const info = @typeInfo(T).@"union";
        var kinds: [info.field_names.len]KindSet = undefined;
        var owner: [@typeInfo(Kind).@"enum".field_names.len]?usize = @splat(null);
        var taken = KindSet.empty;
        for (info.field_names, info.field_types, 0..) |name, Payload, index| {
            kinds[index] = payloadKinds(T, name, Payload, cfg, form);
            // An integer that may be text takes a string too.
            if (form.int_text_choice and meta.optionDepth(.int_text, Payload, cfg) == 0 and meta.memberIntText(T, name, Payload, cfg)) {
                kinds[index].insert(.string);
            }
            var it = kinds[index].iterator();
            while (it.next()) |kind| {
                if (owner[@backingInt(kind)]) |first| {
                    @compileError("variants `" ++ info.field_names[first] ++ "` and `" ++ name ++ "` both take " ++ @tagName(kind) ++
                        ", so an untagged union cannot tell them apart (a tagged union can): " ++ @typeName(T));
                }
                owner[@backingInt(kind)] = index;
                taken.insert(kind);
            }
        }
        if (form.empty_list_is_empty_object) {
            if (owner[@backingInt(Kind.array)]) |list| {
                if (owner[@backingInt(Kind.object)]) |object| {
                    @compileError("variants `" ++ info.field_names[list] ++ "` and `" ++ info.field_names[object] ++ "` take a list and an object, " ++
                        "and this format writes an empty one of either as the same text, so an untagged union cannot tell them apart: " ++ @typeName(T));
                }
            }
        }
        var by_value: [value_kind_count]?usize = @splat(null);
        by_value[@backingInt(typed.ValueKind.null)] = owner[@backingInt(Kind.null)];
        by_value[@backingInt(typed.ValueKind.bool)] = owner[@backingInt(Kind.bool)];
        by_value[@backingInt(typed.ValueKind.string)] = owner[@backingInt(Kind.string)];
        by_value[@backingInt(typed.ValueKind.bytes)] = owner[@backingInt(Kind.bytes)];
        // Without byte strings, a document may still mark bytes (YAML `!!binary`). They go to the variant of bytes, which
        // takes the kind string there.
        if (!form.byte_strings) {
            for (info.field_types, 0..) |Payload, index| {
                if (takesBytes(Payload)) by_value[@backingInt(typed.ValueKind.bytes)] = index;
            }
        }
        by_value[@backingInt(typed.ValueKind.array)] = owner[@backingInt(Kind.array)];
        by_value[@backingInt(typed.ValueKind.object)] = owner[@backingInt(Kind.object)];
        const integer = owner[@backingInt(Kind.integer)];
        const float = owner[@backingInt(Kind.float)];
        const integer_type: ?type = if (integer) |index| integerCarrier(info.field_types[index], cfg, form) else null;
        if (integer != null and float != null and integer.? != float.?) {
            if (meta.isTargetSized(integer_type.?)) {
                @compileError("variant `" ++ info.field_names[integer.?] ++ "` is read through " ++ @typeName(integer_type.?) ++
                    ", whose range depends on the target, and the union has a float variant, which takes the numbers that this one cannot hold, " ++
                    "so the variant of a number would depend on the target: " ++ @typeName(T));
            }
        }
        const final = kinds;
        return .{
            .kinds = &final,
            .taken = taken,
            .by_value = by_value,
            .integer = integer,
            .float = float,
            .integer_type = integer_type,
        };
    }
}

/// The integer type that a variant of integer kind is read through, which decides whether an integer token fits it: the
/// integer itself, a packed struct's backing integer, an enum's tag type, the carrier of a nested untagged union, and `i128`
/// (the type of an integer key) for a tagged union.
fn integerCarrier(comptime Payload: type, comptime cfg: anytype, comptime form: Form) type {
    if (meta.isPacked(Payload)) return meta.PackedInt(Payload);
    return switch (@typeInfo(Payload)) {
        .int => Payload,
        .@"enum" => |info| info.tag_type,
        .@"union" => if (meta.unionRepr(Payload) == .untagged) plan(Payload, cfg, form).integer_type orelse i128 else i128,
        else => i128,
    };
}

fn refuse(comptime Union: type, comptime variant: []const u8, comptime why: []const u8) noreturn {
    @compileError("variant `" ++ variant ++ "` takes no kind of value, since " ++ why ++ ": " ++ @typeName(Union));
}

/// Whether a variant of payload type `Payload` holds bytes: a byte array, a `ByteString`, or an untagged union with such a variant.
fn takesBytes(comptime Payload: type) bool {
    return switch (@typeInfo(Payload)) {
        .array => |array| array.child == u8,
        .@"union" => |u| meta.unionRepr(Payload) == .untagged and for (u.field_types) |Inner| {
            if (takesBytes(Inner)) break true;
        } else false,
        else => Payload == typed.ByteString,
    };
}

/// The kind of a variant that is bytes. Where the format takes a choice, `list` is an array to every rule.
fn bytesKind(comptime Union: type, comptime variant: []const u8, comptime Payload: type, comptime cfg: anytype, comptime form: Form) Kind {
    if (form.byte_strings) return .bytes;
    if (!form.bytes_choice) return .string;
    const choice = meta.memberOption(.bytes, Union, variant, Payload, cfg) orelse typed.missingBytes("`" ++ variant ++ "` of " ++ @typeName(Union));
    return if (choice == .list) .array else .string;
}

/// The kinds a variant of payload type `Payload` takes.
fn payloadKinds(comptime Union: type, comptime variant: []const u8, comptime Payload: type, comptime cfg: anytype, comptime form: Form) KindSet {
    if (typed.hasHook(Payload, "zerdeDecode") or typed.hasHook(Payload, "zerdeEncode")) refuse(Union, variant, "its wire form is a hook");
    if (meta.isPacked(Payload)) return KindSet.initOne(.integer);
    return switch (@typeInfo(Payload)) {
        .void => KindSet.initOne(.null),
        .bool => KindSet.initOne(.bool),
        .int => KindSet.initOne(.integer),
        .float => KindSet.initOne(.float),
        // An enum in name form takes its number too. A non-exhaustive one is written as its number for a value without a name,
        // and some formats write every value as its number.
        .@"enum" => |e| if (meta.effectiveEnumRepr(Payload, cfg) == .integer)
            KindSet.initOne(.integer)
        else if (e.mode == .nonexhaustive or form.enums_are_numbers)
            KindSet.initMany(&.{ .string, .integer })
        else
            KindSet.initOne(.string),
        .array => |array| KindSet.initOne(if (array.child == u8) bytesKind(Union, variant, Payload, cfg, form) else .array),
        .pointer => |pointer| switch (pointer.size) {
            .slice => KindSet.initOne(if (pointer.child == u8) .string else .array),
            else => if (pointer.size == .one and typed.isTextLiteral(pointer.child))
                KindSet.initOne(.string)
            else
                refuse(Union, variant, "a pointer to one value is not followed, so a recursive union goes through a slice or a SortedMap"),
        },
        .optional => refuse(Union, variant, "an optional would take null a second time; a variant without payload takes null"),
        .@"struct" => |s| blk: {
            if (Payload == typed.ByteString) break :blk KindSet.initOne(bytesKind(Union, variant, Payload, cfg, form));
            if (typed.isRaw(Payload)) refuse(Union, variant, "a Raw item may be of any kind");
            if (typed.isNativeItem(Payload)) refuse(Union, variant, "it is an item of one format, which has no kind");
            if (Payload == Uuid) refuse(Union, variant, "a Uuid is a text in some formats and bytes or an item of its own in others");
            if (Payload == Timestamp) refuse(Union, variant, "a Timestamp is a text in some formats and an item of its own in others");
            if (s.is_tuple) refuse(Union, variant, "a tuple has no wire form");
            // A struct by position is an array to every rule here: it takes no object, though a read of the struct alone does.
            break :blk KindSet.initOne(if (meta.structRepr(Payload) == .array) .array else .object);
        },
        .@"union" => |u| blk: {
            if (u.tag_type == null) refuse(Union, variant, "a union without a tag type has no wire form");
            if (meta.unionRepr(Payload) == .untagged) break :blk plan(Payload, cfg, form).taken;
            // A tagged union is its variant's key when the variant has no payload, and a map of one entry otherwise.
            var set = KindSet.empty;
            for (u.field_names, u.field_types) |name, P| {
                if (P != void) {
                    set.insert(.object);
                } else switch (meta.effectiveFieldKey(Payload, name, cfg)) {
                    .text => set.insert(.string),
                    .integer => set.insert(.integer),
                }
            }
            break :blk set;
        },
        else => refuse(Union, variant, "its type has no wire form"),
    };
}

/// Whether a value of union `T` can be a null on the wire: an untagged union with a variant that takes null, directly or in an
/// untagged union it holds. An optional of it could not tell its own null from that variant.
pub fn takesNull(comptime T: type) bool {
    comptime {
        if (@typeInfo(T) != .@"union" or meta.unionRepr(T) != .untagged) return false;
        for (@typeInfo(T).@"union".field_types) |Payload| {
            if (Payload == void or takesNull(Payload)) return true;
        }
        return false;
    }
}

/// The compile error of an optional whose child takes null.
pub fn assertOptionalChild(comptime Child: type) void {
    if (comptime takesNull(Child)) {
        @compileError("an optional of an untagged union takes null twice, so Some(null variant) would read back as none: " ++ @typeName(Child));
    }
}
