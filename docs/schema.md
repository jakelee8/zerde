# Schemas

How a Zig type says what it looks like on the wire, and what a read of it accepts. The formats are in [formats.md](formats.md), and reads and writes in pieces are in [streaming.md](streaming.md).

## Options

`zerde` accepts configuration at two levels:

- call-site config passed to `serializeWith`, `deserializeWith`, `parseSliceWith`, or `parseSliceAliasedWith`
- per-type config through `pub const serde = .{ ... }`

Supported typed-layer options today:

- `rename_all`
- `omit_null_fields`
- `deny_unknown_fields`
- `deny_null_lists`: a `null` for a list, a `SortedMap` or a `ByteString` is a type error ([Optional fields](#optional-fields))
- `deny_byte_lists`: a list of integers for a `[N]u8` or a `ByteString` is a type error ([Byte fields](#byte-fields))
- `field_order`: `.declaration`, `.length_first`, `.bytewise`, `.encoded_key` or `.utf16` (RFC 8785); when unset, the format chooses
- `declared_in_order`: the struct declares its fields in the order of their CBOR encoded keys: shorter text keys first, integer keys before text keys, ascending. The declaration is then the canonical order.
  - Any CBOR use of a type with a field out of that order is a compile error that names the first such field. `typed.declaredOrderFault` is the check, for use in a test.
  - A type with extras cannot declare it.
  - A strict CBOR read of the type is one merge walk over the fields and the keys. It resolves an absent field when the next key arrives, or at the end. It keeps no seen flags and makes no final pass over the fields after the last key.
  - A lenient read and every write behave as for any type.
  - For an input with two faults, the reported error can differ from that of a type without the option: a missing field is reported when the next key arrives, not at the end.
- `enum_repr` of an enum and `union_repr` of a union; see [Unions](#unions) and [Untagged unions](#untagged-unions)
- `struct_repr` of a struct, of a type only: `.array` writes it by position; see [Structs by position](#structs-by-position)
- `bytes`, of a type, a field or a call: how JSON carries byte strings; see [Byte fields](#byte-fields)
- per-field `int_text`: JSON carries the integer as a string; see [Integers as text](#integers-as-text)
- `extras`, of a type only; see [Extras](#extras)
- per-field `rename`
- per-field `key`: an integer map key, for formats that allow one (CBOR); the binary format writes no keys and ignores it
- per-field `optional`: `.lenient` (the default), `.nullable` or `.absent`; see [Optional fields](#optional-fields)
- per-field `min`, `max`, `min_len`, `max_len`, `elem`, `validate` and `validate_bytes`; see [Bounds and `check`](#bounds-and-check)

An option is checked when the call is compiled, so a limit is never dropped in silence:

- An option of a type is about that type, and its kind must have it. A struct takes `rename_all`, `omit_null_fields`, `deny_unknown_fields`, `deny_null_lists`, `deny_byte_lists`, `field_order`, `declared_in_order`, `struct_repr`, `bytes`, `fields` and `extras`. A union takes `rename_all`, `union_repr`, `deny_null_lists`, `deny_byte_lists`, `bytes` and `fields`. An enum takes `enum_repr`. Any other is a compile error, such as `struct_repr` on an enum. A type with a `zerdeEncode` hook takes `bytes` too, which its encoder writes by.
- A general option of a call (`bytes`, `rename_all`, `omit_null_fields`, `deny_unknown_fields`, `deny_null_lists`, `deny_byte_lists`, `field_order`, `declared_in_order`, `enum_repr`) is a policy for whatever the call reaches. It compiles for every type, also when no type that it reaches uses it, so one config serves many types. Three uses do not compile, since the option would be dropped in silence:
  - `enum_repr = .name` over an enum field that has `int_text` ([Integers as text](#integers-as-text)),
  - `bytes = .uuid` where it reaches bytes that are no `[16]u8`, in JSON ([Byte fields](#byte-fields)),
  - `deny_byte_lists` in a JSON read of a byte field whose choice of `bytes` is `.list` ([Byte fields](#byte-fields)).
- An option of a call that names something (`fields.<name>`, and each option below it) has to find it, in some type that the call reaches.
- A misspelled name (`deny_unknown_field`) is a compile error, and so is an option of a type only in a call (`struct_repr`, `union_repr`, `extras`).

A field's options must fit the field: `optional` on a field that is not optional and a bound that does not fit its type (`max` on a text) are compile errors. A format's options that the format does not have are compile errors too. These rules hold for the `serde` of every type that the call reaches.

An example with both levels:

```zig
const std = @import("std");
const zerde = @import("zerde");

const User = struct {
    firstName: []const u8,
    createdAt: i64,
    nickname: ?[]const u8,

    pub const serde = .{
        .rename_all = .snake_case,
        .fields = .{
            .createdAt = .{ .rename = "created_at_unix" },
        },
    };
};

pub fn main() !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();

    try zerde.serializeWith(zerde.json, &out.writer, User{
        .firstName = "Franky",
        .createdAt = 42,
        .nickname = null,
    }, .{
        .omit_null_fields = true,
    }, .{});
}
```

## Byte fields

A `[N]u8` field and a `zerde.ByteString` (`struct { bytes: []const u8 }`, for a length known only at run time) are native byte strings in CBOR, MessagePack, BSON and the binary format. A `[]const u8` field is a text string in every format. Text that is not UTF-8 is `error.InvalidUtf8` in every format, so other bytes go in a byte field, in a format that has byte strings or in ZON. A string literal's type, a pointer to a `u8` array that ends in a 0 sentinel (`*const [N:0]u8`), is text in every format and in both directions, as a `[]const u8` is: a read takes a text of exactly N bytes (`error.LengthMismatch` otherwise), a list of integers, null and the option `bytes` do not apply to it, and in an untagged union it has the kind string. An array value (`[N]u8`, `[N:0]u8`) and a pointer to an array without the 0 sentinel (`*const [N]u8`) are byte fields. In CBOR, MessagePack and BSON, a byte field never reads a text string, and a text field never reads a byte string. JSON has no byte type and encoders disagree about it, so the serde option `bytes` states how JSON carries byte strings, and there is no default: a byte field, or bytes at the root, without a choice is a compile error that names it. Every other format has one form for bytes and does not look at the option. The choices (`zerde.BytesEncoding`):

| `bytes` | A write | A read |
| --- | --- | --- |
| `.base64` | padded standard base64 (RFC 4648 §4) | a string in either alphabet, with or without padding, or a list of integers |
| `.base64url` | unpadded URL-safe base64 (RFC 4648 §5) | as `.base64` |
| `.string` | the raw bytes in a string; bytes that are not UTF-8 are `error.InvalidUtf8` | a string, or a list of integers |
| `.list` | an array of integers | an array of integers only |
| `.uuid`, for a `[16]u8` | the text of a UUID (RFC 9562) in lowercase | that text with digits of either case, or a list of integers |

The text of a UUID is 32 hexadecimal digits in groups of 8, 4, 4, 4 and 12, with a hyphen between them. Any other text is `error.InvalidUuid`: braces, a prefix such as `urn:uuid:`, and hyphens that are missing or elsewhere. The version is not checked. `.uuid` on bytes that are no `[16]u8` (or `[16:0]u8`) is a compile error: a field option in every format, and the choice of a type or a call in JSON. The choice is about JSON alone; [`zerde.Uuid`](#uuids) is the type that is a UUID in every format.

A base64 text that does not decode is `error.InvalidBytes`. A text whose length gives another number of bytes than a `[N]u8` has is `error.LengthMismatch`, which is found first. The array of a `.list` is a container: it counts for the nesting limit of 128 in a write and in a read (`error.JsonNestingTooDeep`).

The choice is stated in one of four places, and the first one of these wins:

1. the call, for a field: `serde.fields.<name>.bytes`,
2. the type, for a field or a union's payload: `serde.fields.<name>.bytes`,
3. the type: `serde.bytes`,
4. the call: `bytes`.

So the call's `bytes` fills in for the types that state none and never replaces the choice of a type: a key that states `.base64url` keeps it inside a message that states `.base64`. A field option goes on a `[N]u8`, a `ByteString` or an optional of one. For the items of a list and the values of a sorted map it goes in `.elem`, as bounds do, and on another type it is a compile error. A choice that a type states reaches its own fields and payloads, through optionals, arrays, lists, pointers and sorted maps, up to the next struct or union, which has its own `serde`.

```zig
const Token = struct {
    key: zerde.ByteString,
    chain: []const [32]u8,

    pub const serde = .{ .bytes = .base64url, .fields = .{ .chain = .{ .elem = .{ .bytes = .base64 } } } };
};
```

An [encode hook](#wire-types-with-hooks) writes bytes as the choice that reaches its type says, and `json.valueWriter`, `resumable.Render` and `value.serializeWith` take `bytes` in their own options, since they have no schema (see [streaming.md](streaming.md)). Their bytes have any length, so `.uuid` is a compile error there and in a hook that writes bytes. A hook or a value writer that writes no bytes states nothing.

A `[N]u8` and a `ByteString` in each format but the binary format also read a list of integers, which is what serde writes for bytes by default. In JSON the list is read whatever `bytes` says. The serde option `deny_byte_lists` refuses it (`error.UnexpectedType`) in every format, with the reach of [`deny_null_lists`](#optional-fields): a type states it for its own fields or payloads, and a call for every type that it reads. It suits a data model where a list of integers is another value than bytes. A byte field whose choice of `bytes` is `.list` has no other form in JSON, so a JSON read of one under the option is a compile error. Each item is read as a `u8` field is (`256` is `error.IntegerOverflow`). A `[N]u8` takes exactly `N` items (`error.LengthMismatch`). The list is held to the same `max_len` and `max_string_len` as a byte string. A `ByteString` that is not optional also reads `null` as empty. CBOR also reads tag 64 around a byte string (RFC 8746), which cbor-x writes for a `Uint8Array`; in an untagged union it has the kind bytes, while a list has the kind array. A strict CBOR read takes none of these: a byte string alone.

## Integers as text

A JavaScript reader holds every number as a binary64, so an integer beyond 2^53 does not survive it as a JSON number. The serde option `int_text = true` of a field carries its integer as decimal text in JSON: a write puts out a string of the digits, and a read takes such a string or a number.

```zig
const Order = struct {
    id: u64,
    parts: []const u64,

    pub const serde = .{ .fields = .{ .id = .{ .int_text = true }, .parts = .{ .elem = .{ .int_text = true } } } };
};
// {"id":"9007199254740993","parts":["1","2"]}
```

Where the option goes:

- On a field, or on a variant with a payload, whose type is written as one integer: an integer, a `packed struct`, or an enum in integer form (`enum_repr = .integer`, where the call's word comes before the type's).
- It goes through an optional and a pointer to one value. For the items of a list or an array and the values of a `SortedMap` it goes in `.elem`, at any depth.
- The type states it in `serde.fields.<name>`, or the call does, and the call comes first. `int_text = false` in a call turns off the type's. No type and no call has the option as a whole, so a type names its fields.
- On any other type it is a compile error: a float, a text, a `[N]u8` with or without `.elem`, an enum in name form (also one that a call's `enum_repr = .name` puts there), and a type with `zerdeDecode` or `zerdeEncode`.

What a write and a read do:

- A write puts out the digits, with `-` for a negative value and `"0"` for zero. A canonical write does so for every value.
- The text of a read is a JSON number by the grammar of RFC 8259 section 6, and gives what the same number without quotes gives in the field. So `"2.0"`, `"1e2"`, `"1e+21"` and `"-0"` are read.
- Any other text is `error.InvalidNumber`: white space, `+`, a leading zero, `_` and `""` included.
- The field then decides, as for a number: a fraction is `error.UnexpectedType`, a value that the integer type does not hold is `error.IntegerOverflow`, a number that names no tag is `error.InvalidEnumTag`, and bits that a packed struct does not define are `error.InvalidValue`. `min` and `max` apply to the value.
- A text is at most 64 bytes longer than the decimal digits of the largest magnitude of the type, the sign counted in the 64. The length is counted after the escapes are decoded. A longer text is `error.InvalidNumber`. A read allocates nothing for it, and `max_string_len` counts it.
- Another token gives the error that it gives without the option, and an optional reads and writes `null`.
- With diagnostics, `expected` is the kinds integer and string, and a refused text is reported at the start of its value.
- Every other format holds the integer, in the bytes that it has without the option. A `Value` keeps the string, and a hook reads and writes text itself.

In an [untagged union](#untagged-unions) a variant with the option takes the kinds integer and string in JSON, so a variant of text cannot stand beside it.

## Times

`zerde.Timestamp` (`struct { nanoseconds: i96 }`) is an instant: the nanoseconds since 1970-01-01T00:00:00Z without leap seconds. `split` gives the seconds, rounded down, and the nanoseconds after them, `join` is its inverse, and `floor(.second)`, `floor(.millisecond)` and `floor(.microsecond)` drop what a form of that unit cannot hold.

| Format | Writes | A write refuses | Also reads |
| --- | --- | --- | --- |
| CBOR | tag 0 around the text | years outside 0000 to 9999 (`error.TimestampOutOfRange`) | the text without a tag, tag 1 with an integer or a float of seconds |
| CBOR, deterministic | the text without a tag | the same | a strict read takes nothing else |
| MessagePack | extension -1, the shortest of its three lengths | seconds outside an `i64` | the other two lengths, the text |
| BSON | a datetime | a part below a millisecond (`error.InexactTimestamp`), milliseconds outside an `i64` | the text |
| JSON, YAML, ZON | the text | years outside 0000 to 9999 | |
| TOML | an offset date-time, in UTC | years outside 0000 to 9999 | the text |
| Binary format | the seconds as an `i64`, the nanoseconds as a `u32` | seconds outside an `i64` | |
| Wire layout | `wire.Timestamp` (`extern struct { seconds: i64, nanoseconds: u32 }`) | seconds outside an `i64` | |

- The text is RFC 3339: a write puts out `2026-12-24T19:26:20.5Z`, in UTC with `T` and `Z` in capitals, without zeros at the end of the fraction and without a fraction when it is zero. A read takes any offset, `t` and `z`, and a space for the `T`. A strict CBOR read takes only the written form (`error.NonDeterministicEncoding`).
- A read takes a text of at most 64 bytes, counted after unescaping (`Timestamp.max_read_text`). The digits of a fraction have no bound of their own, and no writer puts out 38 of them.
- A date that does not exist, a leap second (`:60`), a text of another form or a longer one, a MessagePack extension of another length and a CBOR tag 1 float that is NaN or infinite are `error.InvalidTimestamp`. A digit other than zero after the ninth of a fraction is `error.InexactTimestamp`, and in a strict read the long text is `error.NonDeterministicEncoding`.
- A number without a tag is refused, because it can be seconds or milliseconds. A tag 1 number whose seconds do not fit an `i64` is `error.TimestampOutOfRange`; a float gives the nearest nanosecond.
- As a variant of an untagged union the type is a compile error.
- TOML has four kinds of date and time, which its parser reads by the rules of TOML 1.1: the seconds can be left out, and a space can stand for the `T`. An offset date-time is an instant, and a read of it cuts off the digits of a fraction after the ninth, at any length. A local date-time, date and time name no instant: a `Timestamp` field refuses them (`error.UnexpectedType`), and `toml.Local` holds their text. A date that does not exist refuses the document (`error.InvalidTimestamp`), in a member that no field declares too.

## UUIDs

`zerde.Uuid` (`struct { bytes: [16]u8 }`) is a UUID, written in the format's own form for one, or as its text. `text` gives the text in lowercase and `parse` reads it, by the rules of the `bytes` choice `.uuid` ([Byte fields](#byte-fields)).

| Format | Writes | Also reads |
| --- | --- | --- |
| CBOR | tag 37 around the 16 bytes | the bytes without a tag or under tag 64 (a `Uint8Array`), the text |
| CBOR, deterministic | the 16 bytes without a tag | a strict read takes nothing else |
| BSON | a binary of subtype 4 | a binary of subtype 0 or of its old form 2, the text |
| MessagePack | a bin of 16 bytes, since it has no type for a UUID | the text |
| JSON, TOML, YAML, ZON | the text | |
| Binary format | the 16 bytes, without a length | |
| Wire layout | `[16]u8` | |

- Bytes of another length and a text of another form are `error.InvalidUuid`. The version and the variant are not checked.
- A BSON binary of any other subtype is `error.UnexpectedType`, the old UUID subtype 3 included: drivers wrote its bytes in three orders, and the input does not say which. A `bson.Element` holds it.
- A list of integers is refused, and no option is needed for that. `bytes` says nothing about a `Uuid`.
- As a variant of an untagged union the type is a compile error, and so is a bound on it.
- A `[16]u8` is bytes and no UUID: BSON writes it with subtype 0 and reads it from any subtype, and a CBOR read refuses tag 37 at it.

## Items of one format

| Type | Holds |
| --- | --- |
| `bson.ObjectId`, `bson.Decimal128` | the 12 and 16 bytes of the element |
| `bson.Element` | an element of any type: its type byte and its payload |
| `msgpack.Ext` | an extension: its type and its data |
| `toml.Local` | the text of a local date-time, date or time |

Each is read and written in its own format alone; in another it does not compile, as `cbor.Raw` does not. CBOR needs no such type: a `cbor.Raw` holds a tagged item. As a variant of an untagged union each is a compile error. A write checks an `Element` as a read skips one, so data that is not one payload of its type is `error.InvalidNative`. An aliased read hands out the input's own bytes as their data.

A dynamic `Value` has three variants for what has no other: `timestamp`, a `zerde.Timestamp`, `uuid`, a `zerde.Uuid`, and `native`, an item that only its own format can write.

A `value.Native` is its `bytes`, the flag `allocated`, which says that `deinit` frees them, and its `kind`, which names the format and holds the type byte that the format keeps beside the bytes:

| `kind` | `bytes` |
| --- | --- |
| `.cbor` | a tagged item, head included |
| `.msgpack`, with the type of the extension | the data of the extension |
| `.bson`, with the type of the element | the payload of the element |
| `.toml` | the text of a local date-time, date or time |

- A CBOR tag 0 or 1, a MessagePack extension -1, a BSON datetime and a TOML offset date-time are read as `timestamp`. A malformed one is an error. The instant is kept, and its spelling is not: a write puts out the form of its own format.
- A CBOR tag 37 and a BSON binary of subtype 4 are read as `uuid`, and one that does not hold 16 bytes is `error.InvalidUuid`. A write puts it out as a `zerde.Uuid`.
- Any other CBOR tag, MessagePack extension or BSON element type, and a TOML local date-time, date or time, is `native`, checked as a skipped item is. So is a BSON binary of a subtype other than 0, 2 and 4, such as an MD5. Subtype 2, the old form of 0, is read as `bytes` and written as 0, and an integer is written as BSON's 32-bit type where it fits.
- A write in another format is `error.NativeValue`. A text format writes a `timestamp` as text.
- A write in the item's own format checks it, whatever made it. What is not one item of its kind is `error.InvalidNative`, and so is a type that `Value` has another variant for: a CBOR item that does not start with a tag, or starts with 0, 1, 37 or 55799; the MessagePack type -1; a BSON double, string, document, array, boolean, datetime, null, int32, int64 or binary of subtype 0, 2 or 4; a TOML text that the parser does not take whole as one of the three local kinds.

So a MongoDB document can be read, inspected and written back as BSON. To convert it to JSON, the program first replaces the ObjectIds, since only it knows the form that its reader expects.

## Unions

A tagged union (`union(enum)`) is written as its variant name when the variant has no payload. Otherwise it is written as a map with one entry: the name and the payload. The name follows `rename_all` and per-field `rename`, as for a struct field. A read accepts only those two forms: one entry with a known name, or a bare name for a variant without a payload. This is the form of serde's externally tagged enums and of `std.zon`.

| format | a variant without payload | any other variant |
| --- | --- | --- |
| JSON, CBOR, MessagePack, BSON, YAML | the name as text | a map, object or document of one entry |
| ZON | the enum literal `.name` (a read also takes a string) | `.{ .name = payload }` |
| TOML | a string | an inline table, `{ name = payload }`; at the root, a table of one member |
| binary format | the number of its tag | the number of its tag, then the payload |

A union at the root of a TOML or BSON document needs a payload, since the root is a table. A union without any payload there is a compile error. In a union that has one, a write of a variant without a payload is `error.TomlInvalidTopLevelType` in TOML and `error.BsonRootMustBeDocument` in BSON (see [What a format cannot hold](formats.md#what-a-format-cannot-hold)).

The binary format has no names. A variant goes there by the number of its tag, as an enum does. So a new variant goes at the end of the union or of a tag type with stated numbers.

A variant can have an integer key like a struct field (`.fields = .{ .get = .{ .key = 2 } }`). A variant without a payload is then the bare integer. Any other variant is `{2: payload}`. Integer variant keys need a format with integer keys (CBOR), or the binary format, which writes no keys. Text and integer keys can mix in one union.

An enum is written as its name by default (MessagePack and the binary format write its number). Set `pub const serde = .{ .enum_repr = .integer }` on the enum, or `.enum_repr = .integer` at the call site, to write its number instead. Such an enum reads only a number. An enum in name form reads a name or a number. A value of a non-exhaustive enum that has no name is written as its number in every format.

## Untagged unions

Some data has no tag: the next value is a number, a string, a list or a map, and that alone says which variant it is. `pub const serde = .{ .union_repr = .untagged }` on a union writes the payload alone and reads the variant from the kind of the value in the input. It is a property of the union type (a call-site `union_repr` is a compile error), and it works in every format but the binary format, whose input states no kind (a compile error). CBOR and JSON also have it in the resumable read and write. `Wire(T)` and tagged unions are unchanged.

```zig
const Scalar = union(enum) {
    none: void, // null
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};
const Item = union(enum) {
    scalar: Scalar,
    list: []const Scalar,
    object: zerde.SortedMap(Scalar),
    pub const serde = .{ .union_repr = .untagged };
};
```

`Item` goes through CBOR and JSON only, since only they write a `SortedMap` (see [Sorted maps](#sorted-maps)).

The kinds are `null`, `bool`, `integer`, `float`, `string`, `bytes`, `array` and `object`. Each variant takes the kinds of its payload:

| payload | kind |
| --- | --- |
| `void` | null |
| `bool` | bool |
| an integer, a `packed struct`, an enum with `enum_repr = .integer` | integer; in JSON with [`int_text`](#integers-as-text), integer and string |
| a float | float |
| an enum with `enum_repr = .name` | string (only: its number form is not a kind here); string and integer where the enum can be written as its number: a non-exhaustive enum, whose values without a name are, and every enum in MessagePack |
| `[]const u8` | string |
| `[N]u8`, `ByteString` | bytes; in TOML, YAML and ZON, which have no byte string, string; in JSON, array where the choice of `bytes` is `.list`, and string otherwise. A YAML `!!binary` scalar goes to it too |
| any other slice or array | array |
| a struct with `struct_repr = .array` | array |
| any other struct, a `SortedMap` | object |
| an untagged union | the kinds of its variants |
| a tagged union | per variant: string (integer for an integer key) for one without payload, object for any other |

Each kind may belong to at most one variant. A union that breaks this is a compile error that names the variants and the kind: two structs, `i32` and `i64`, `[]const u8` and `ByteString` in JSON. Keep the tagged form for such a union. A variant whose payload has no kind of its own is a compile error too: an optional (a `void` variant is the null), a pointer to one value, a `Raw`, a type with `zerdeDecode` or `zerdeEncode`, a tuple. `rename_all` on the union, and `rename` or `key` on a variant, are compile errors, since the variants have no names on the wire; `min`, `max`, `min_len`, `max_len` and `elem` apply to the payload. An optional of a union that takes null is a compile error, since `Some(null)` would read back as `none`. A call-site `enum_repr = .integer` can make a valid union overlap, by turning a name-form enum into an integer.

ZON writes an empty list and a struct without written fields as the same text, `.{}`. So in ZON a union with a variant of kind array and a variant of kind object is a compile error. In a union with one of the two, `.{}` goes to that variant.

A number goes to a variant by its token, never by its value: in JSON a fraction or an exponent makes a float (`2` is an integer; `2.0`, `1e2` and `-0.0` are floats; `-0` is an integer), and in CBOR a head of major type 7 is a float. TOML, YAML and ZON also go by the literal, and MessagePack and BSON by the type of the number. `std.zon` writes a whole float such as `2.0` as `2`, so from its output that number is an integer. zerde writes `2.0` there. With an integer and a float variant, each token goes to its own variant, with one exception: an integer token that the integer variant's type cannot hold goes to the float variant (`300` for a `u8`, `-1` for a `u32`, `100000000000000000000` for an `i64`), as serde does, and it is rounded as any float is. That decision looks at the range of the variant's type alone, so an integer-repr enum or an integer with a bound (`max`) still refuses a value of its own type that it does not take (`error.InvalidEnumTag`, `error.ValueOutOfRange`). An integer variant read through `usize`, `isize` or a C integer type beside a float variant is a compile error, because its range, and so the variant that a number such as 2^40 goes to, would depend on the target. With only one of the number variants, it takes every number and reads it as a field of its type would: a float variant takes `3` as 3.0; an integer variant takes `2.0` and `1e2` in JSON (see "What the CBOR and JSON readers accept") and refuses `2.5` (`error.UnexpectedType`), and in CBOR it refuses a float (`f94000`) with `error.UnexpectedType`. Writers disagree on `2.0` (JavaScript and Go write `2`, Python writes `2.0`), so a union that must treat `2` and `2.0` as one number uses a float variant only, which takes both. A float variant writes a float token: CBOR already does (deterministic CBOR writes `2.0` as `f94000`), and JSON adds `.0` to a whole number (`2.0`, `-0.0`, `100000000000000000000.0`; `1e+21` and `1.5` are as ever). A plain float field is still written `2`. So JSON to CBOR to JSON through untagged unions keeps each number's variant. `json.valueWriter` and `resumable.Render` write a float `2.0` as `2` in JSON, and an untagged union that reads that JSON gets its integer variant. A `zerde.Value`, and so the transcoder, keeps the point, except in canonical JSON. To keep the kind, read with a typed untagged union, or use a union with a float variant and no integer variant, which takes `2` as well.

A value that no variant takes is `error.UnexpectedType`, and with diagnostics `expected` is the kinds the union takes (plus `integer` when it has a float variant) and `found` is the kind of the value, also when the dispatched payload refuses it (an integer variant given `2.5`). A tagged union reports the kinds of its payload instead. The path has no segment for the variant. A CBOR tag is not a kind: `error.UnexpectedTag`, and tag 55799 is read through as for any typed value. The payload is read by the rules of its type, so strict CBOR, repeated keys, `SortedMap` order, bounds and limits hold inside it.

An untagged union opens no container, so it adds no nesting level where the bounds count one (`max_depth`, the region sizes of `wire`, the frames of a resumable read), and its variant names are in no key buffer or window size. `reflect.unionRepr(T)` and `reflect.variantKinds(Format, T, cfg)` describe it.

Two choices differ from what a reader may expect:

- The token decides, and not the value, because a value would not survive a round trip. A float variant that holds `3.0` would read back as the integer variant if a whole number counted as an integer.
- The variants are not tried in order, as serde does, because the resumable read cannot go back over chunks that it has taken. So two variants that take one kind are a compile error, and a variant that refuses its value is an error and not a try of the next one.

## Structs by position

A struct that states `pub const serde = .{ .struct_repr = .array }` is written as an array of its fields in declaration order: `serde` writes a tuple struct of two or more fields so (one of a single field is that field alone), `rmp-serde` every struct, and Go a struct with `toarray` (fxamacker/cbor) or `as_array` (msgpack). It is read from such an array, and also from a map with its names, because each has one meaning. A strict CBOR read, resumable reads included, takes the array only (`error.NonDeterministicEncoding` for a map). A type that does not state the option refuses an array, since the order of its fields is no contract. It is a property of the type: a call-site `struct_repr` is a compile error. The binary format writes every struct by position and ignores it.

```zig
const Point = struct {
    x: i32,
    y: i32,

    pub const serde = .{ .struct_repr = .array };
};
// JSON: [1,-2]. Also read: {"x":1,"y":-2}
```

- The array holds exactly the declared fields. Another count is `error.LengthMismatch`, and `null` in place of the array is a type error. No default fills a field of an array. A map is read by the rules of any struct, with defaults, `deny_unknown_fields`, `rename_all` and `rename`.
- A `null` optional is `null` in the array. The policy `.absent` and a nested optional tell an absent field from `null`, which an array cannot, so they are compile errors on such a type. So are `omit_null_fields`, `extras`, `field_order`, `declared_in_order` and an integer `key` that the type states. The same options of a call reach many types and do not apply to this one.
- In an untagged union it takes the kind array only, so it collides with a list variant.
- TOML writes it inline, where a `null` is `error.TomlNullUnsupported`, as in a list. At the root, a write is a compile error in BSON and TOML, as that of a list is. A read takes it there from a table.
- A wire layout is that of any struct. A strict read takes no unknown member for it, so its size needs no `deny_unknown_fields`.

A Zig tuple stays a compile error: a struct of this kind reads what `serde` writes for one of two or more fields. `reflect.structRepr(T)` says which form a struct has.

## Packed structs

A `packed struct` is one integer in every format: its backing integer, as an enum is its number under `enum_repr = .integer`. It is written and read as that integer in CBOR, JSON, MessagePack, BSON, the binary format, TOML, YAML and ZON, and a list or an optional of them is a list or an optional of integers. An object where the integer is due is a type error, as for any integer field. A field of the type is one value and has no members of its own: any struct-only option in the packed type's own `serde` (`rename_all`, `fields`, `extras`, `omit_null_fields`, `deny_unknown_fields`, `field_order`, `declared_in_order`, `struct_repr`), and a bound (`min`, `max`, `max_len`) on a field that holds one, are compile errors. A packed struct with `zerdeEncode` or `zerdeDecode` keeps its hooks.

A read refuses a bit pattern the type does not define with `error.InvalidValue`: a set bit of a field named `_`, a field of an exhaustive enum type whose bits name no tag, and the same in each field of a nested packed struct. A number too wide for the backing integer is `error.IntegerOverflow`, as for any integer. The type's own `check` runs after that, as a struct's does, on the typed, resumable and wire reads. A write does not check the bits, as a write repeats no read-side check: a value built with a set `_` bit is written as it is and refused when read.

Two kinds of field are compile errors, in the packed struct and in each packed struct nested in it. A `packed union` field has members that are views of the same bits, so no field-by-field check can say which bit patterns it defines. A field whose width depends on the target (`usize`, `isize`, a C integer type, or an enum with one as its tag type) would make the integer differ between wasm32 and a 64-bit target.

On the wire (`wire.Wire(T)`) the backing integer is widened to the smallest of `u8`, `u16`, `u32` and `u64` that holds it, keeping its signedness (`packed struct(u3)` is a `u8`, `packed struct(i32)` an `i32` with its negative values). A backing integer of more than 64 bits is a compile error. `wire.fromWire` refuses a wire integer outside the backing integer's range and a pattern the type does not define with `error.InvalidValue`. A list of packed structs is not a scalar list: `fromWire` checks each element's bits, so it rebuilds the list in its arena.

## Optional fields

A `null` for a list, a `SortedMap` or a `ByteString` that is not optional is read as empty, at a field, an item or the root: Go writes `null` for a nil slice and a nil map. A `min_len` still holds, and a field default is not used, since the input states a value. `?[]T` keeps the two apart. Text, `[N]T` and a struct take no `null`, and a strict CBOR read takes none here, since an empty list has one encoding. An untagged union does not change: `null` goes to its variant without a payload.

The serde option `deny_null_lists` refuses such a `null` (`error.UnexpectedType`). A type states it for its own fields or payloads, through optionals, arrays, lists and sorted maps, up to the next struct or union, which has its own `serde`. A call states it for every type that it reads, a list at the root included, and its word comes before the type's. It suits a JSON merge patch (RFC 7396), where `null` removes a value. An optional still reads its `null`.

A plain `?T` field reads an absent field and `null` alike. It is written as `null` or, with `omit_null_fields`, left out. Three more cases are set in the type or per field:

- `.fields = .{ .x = .{ .optional = .nullable } }`: the field must be present and may be `null`. It is always written. An absent field is `error.MissingField`.
- `.fields = .{ .x = .{ .optional = .absent } }`: the field may be absent but not `null`. It is never written as `null`. An explicit `null` is `error.UnexpectedType`.
- a nested optional, `??T`, as a struct field: absent is the outer `null`, an explicit `null` is `.{ null }`, and the two are written differently (left out, or `null`). Outside a struct field, a nested optional is a compile error.

The binary format has no names, so its bytes are read by position and it writes every field, in declaration order. `omit_null_fields`, `.absent`, `field_order`, `rename_all`, `rename` and `key` do not change its bytes. A plain optional is a presence byte, `00` for `null` or `01` and the value. A `??T` has one for each level: `00` for absent, `01 00` for `null`, `01 01` and the value.

## Bounds and `check`

A field can carry bounds in `serde.fields` (type or call site). `.min_len` and `.max_len` bound the length of text, a `ByteString`, a `Raw` item or an array slice. `.min` and `.max` bound an integer of any width. A diagnostic holds limits as `i128`: where one that is stated does not fit, it gives neither. Bounds also apply to the value inside an optional. A length is checked before its memory is allocated wherever the format states it first (a CBOR definite array or string). An indefinite CBOR array or a JSON array is counted as it is read and stops at `max_len`. A violation is `error.LengthOutOfBounds` or `error.ValueOutOfRange`.

A `Raw` field (or an optional `Raw`, or the elements of an array of them through `.elem`) can also carry `.validate = fn (allocator, bytes) !void`. It runs on the item's own bytes after the read has checked them and their length. Use it for a rule the read cannot know, such as a rule on the item's content (a checksum, a name format). Its error is the read's error. It reads the item with a pull reader of the format (`cbor.pullReader(allocator, bytes, .{})`) and `reader.next()`, so the rule stays in the caller's code. `.validate_bytes` states the most bytes the validator allocates for one item. A read runs the validator on a block of that size, taken from the allocator the read has and given back after the call, so a validator that needs more fails with `error.OutOfMemory`, in a typed read too, where a test finds an understated bound. Without it a typed read passes its own allocator. A wire read (`wire.decode`, `wire.Resumable`, `wire.StreamResumable`) requires it for any `validate`, with `0` for a validator that allocates nothing: it is a compile error otherwise, because the validator's memory comes from a region that the size functions reserve and no function can derive what a function pointer allocates. `cbor.validateScratch(n)` is what `cbor.validate` takes for an item of at most `n` bytes, `cbor.pullReaderScratch(cfg, n)` and `json.pullReaderScratch(cfg, n)` what a validator takes that reads the item with `pullReader(allocator, bytes, cfg)` (the reader's own object is some 8 KB), so a field can state `.validate_bytes = zerde.cbor.pullReaderScratch(.{}, 64)` beside `.max_len = 64` without guessing. Like the other bounds, it runs on read only. On a field that is not a `Raw`, it is a compile error. Which tags, map keys and simple values may appear is not such a rule: the read options `allowed_tags`, `allowed_key_kinds` and `allowed_simple_values` (see [Reader modes and limits](formats.md#reader-modes-and-limits)) decide it, with no validator.

`.elem` bounds each element of an array field. Each option of an `elem` comes from the call, else from the type, as the options of a field do, at every depth. `.keys = .{ .max_len = 8, .elem = .{ .min_len = 1, .max_len = 1024 } }` allows at most eight keys of one to 1,024 bytes each. `.spans = .{ .elem = .{ .min = 0, .max = 65535 } }` bounds every integer. An `elem` can have its own `elem` for an array of arrays, and it applies inside an optional element. Each element is checked as it is read, with the same errors, and a chunked CBOR text element stops at its bound. For a rule across fields, a struct declares `pub fn check(self: T) !void`. It runs once the struct is read, and its error is returned unchanged. Both are read-side checks: the writer does not repeat them, since a sender does not re-validate its own output. Other bounds apply to the field's own value, not to the elements of an array.

```zig
const Revision = struct {
    key: zerde.ByteString,
    level: u8,

    pub const serde = .{ .fields = .{ .key = .{ .max_len = 1024 }, .level = .{ .min = 1, .max = 9 } } };
    pub fn check(self: Revision) error{Invalid}!void {
        if (self.level == 9 and self.key.bytes.len == 0) return error.Invalid;
    }
};
```

## Extras

A struct can collect the members it does not declare. `pub const serde = .{ .extras = "rest" }` names a field of type `cbor.Raw` or `json.Raw` (an empty map when there are none) or an optional one (null when there are none). The extras are one map item of the format. The field is not itself a member, so a key spelled `rest` is just another extra. Unknown members go to it instead of being skipped or refused by `deny_unknown_fields`. Their keys must be text (`error.UnexpectedType` otherwise), and their values are checked and kept as read, by the read's mode and limits. A declared member never lands in it.

In CBOR the map is definite with its keys in ascending order, so strict input gives canonical extras. The writer merges them among the declared members in key order (`field_order` `.encoded_key`); in the default write they follow the declared members. In JSON the object keeps the input order, and its members follow the declared ones; in a canonical write (see [Canonical JSON](formats.md#canonical-json-rfc-8785)) they are merged among the declared members in UTF-16 order, and the object must be canonical already, or `serializeCanonical` canonicalizes it. An extras entry that repeats a declared member is `error.DuplicateField` on write, so no output has a member twice. A CBOR extras key must be definite text with the shortest head (`error.UnexpectedType` for another kind, `error.NonDeterministicEncoding` for another spelling), and where the write merges the extras among the declared members, ascending. A `Raw` built by hand must have the form a read leaves: a definite CBOR map in key order, or a JSON object. The write checks the extras as it checks any `Raw` (see [Raw items](formats.md#raw-items)), in full before the first byte of the map.

## Sorted maps

`zerde.SortedMap(V)` is a map whose keys are data (labels, history, limits). It is a slice of `Entry { key, value }` sorted by encoded text key (shorter first, then bytewise). `get`, `getPtr` and `index` find an entry by binary search, with no hash table and no copy of a key. An aliased read keeps the input's bytes. In a decode into `wire.Wire`, it is `{ entries: Span }` over `{ key: Span, value: Wire(V) }`. CBOR and JSON read and write it as a map of text keys.

Every read refuses a repeated key (`error.DuplicateField`). A strict CBOR read also refuses a key that does not sort after the one before it (`error.NonDeterministicEncoding`). Any other read (lenient CBOR, JSON) accepts the keys in any order and sorts the entries, so the value is always sorted and binary search holds. A write refuses entries out of order (the same errors). A field's `max_len` bounds the entries (checked from the map's head when its length is stated, and at each entry otherwise), and `.elem` bounds each value. A resumable write of one goes entry by entry. A key longer than the window goes through it a piece at a time, and a key follows `trusted_text` as any text does. The write refuses an entry out of order when it reaches it.

## Reflection

`zerde.reflect` describes a schema type as the typed layer sees it, for generators (declarations, grammars, printers) that should not re-derive its rules. Everything is comptime and takes the `cfg` that a read or write takes (`.{}` for none), because call-site overrides and `rename_all` change the wire form:

- `kindOf(T)` is a `Kind`: `bool`, `int`, `float`, `text`, `byte_string`, `byte_array`, `raw`, `timestamp`, `uuid`, `native`, `optional`, `array`, `list`, `pointer`, `enum`, `struct`, `sorted_map`, `packed`, `union`, `hook` or `none`. `packed` is a `packed struct`: one integer, of the type `backing(T)`, with no members (`fields` refuses it). `sorted_map` is a `SortedMap(V)`, a map of text keys to `V`, with no members either.
- `inside(T, hooks)` gives the type and the role (`item`, `field`, `payload`, `key`, `value`, `target`) of each value inside a value of `T`; `hooks` (`.read`, `.write`, `.either`) says which hooks end the walk, and an extras field is marked. `children(T, bounds, cfg)` adds the bounds that a value of `T` with `bounds` gives each of them, and leaves out an extras field. `levels(T)` is 1 for a kind that opens a container and 0 for any other.
- `fields(T, cfg)` lists a struct's fields in declaration order. Each entry has the Zig `name`, the `wire` key (text or integer), the field `type` and its `kind`, its `bounds`, its `optional` policy, `int_text` (whether its integers are carried as [text](#integers-as-text)), `nested_optional`, `has_default`, and whether it is the `extras` field. `defaultOf(T, name)` gives a default.
- `structRepr(T)` is `.map` or `.array`, a [struct by position](#structs-by-position), whose `wire` keys are the names a read takes in a map.
- `writeOrder(T, Format, cfg, format_cfg)` gives the indexes of the members a write emits, in order, for example `zerde.reflect.writeOrder(T, zerde.cbor, .{}, .{ .deterministic = true })`.
- `variants(T, cfg)` lists a union's variants with their `wire` key, payload type and `int_text`. For an untagged union that key, and the `wire` key `wire.describe` copies, name nothing on the wire; `unionRepr(T)` says which kind of union it is and `variantKinds(Format, T, cfg)` gives the kinds each variant takes in `Format` (a format module such as `zerde.json`). `enumInfo(T, cfg)` gives an enum's values and how a write carries them. `intRange(T)` gives the limits of an integer type, and `childOf(T)` the element type. The numbers of `enumInfo` and `intRange` are `comptime_int`, so they hold an integer of any width.

A description is shallow: a field carries its `type`, and a generator describes that type in turn, so recursive types need no special handling. `tests/fields_tests.zig` builds a small declaration generator from it.

## Wire types with hooks

A type decides its own wire form with hooks, for a layout the typed walk cannot derive (a span, an optional that is an array of zero or one item, a union as `[tag, payload]`). Declare any of:

- `pub fn zerdeDecode(allocator: std.mem.Allocator, reader: anytype) anyerror!T`: reads exactly one item from a pull reader (`next`, `skip`; see [Pull reader](streaming.md#pull-reader)) under the read's mode and limits. A hook that leaves part of its item unread is `error.HookIncomplete`.
- `pub fn zerdeEncode(self: T, encoder: anytype) anyerror!void`: writes one item through an `Encoder`: `writeNull`, `writeBool`, `writeInt`, `writeFloat`, `writeText`, `writeBytes`, `writeRaw`, and `beginArray(len)`/`endArray`, `beginMap(len)`/`endMap`. It streams, with no buffering and no allocation. The caller states each length up front and meets it exactly (a map takes twice as many items: key, value, ...). The caller also writes a map's entries in the order the output needs. In a write that is neither deterministic nor canonical a repeated key is written as given, and a read then refuses it. It keeps the guarantees of `cbor.valueWriter` that it can: a wrong count is `error.LengthMismatch`, nesting is at most 128 counted with the containers around the hook's item, text must be UTF-8, `writeRaw` takes one checked item, and the item must be complete when the hook returns. In a deterministic CBOR write, each key must sort after the previous one by its encoded bytes (`error.NonDeterministicEncoding`, `error.DuplicateField`). A key is a scalar or a `writeRaw` item of at most 1024 encoded bytes (`error.KeyTooLong`; `error.UnexpectedType` for an array or map). In a canonical JSON write it also checks numbers and `writeRaw` text, and the keys of a map must rise in UTF-16 order, with the same key bound; `serializeCanonical` gives the hook an encoder that sorts instead (see [Canonical JSON](formats.md#canonical-json-rfc-8785)).
- `pub fn zerdeFree(self: T, allocator: std.mem.Allocator) void`: what `zerde.free` calls to release what `zerdeDecode` allocated. Without it, the value is left alone.

The hooks work for any struct, union or enum, as a field, an element or an optional, in CBOR and JSON. In every other format, a write of a type with `zerdeEncode` and a read of a type with `zerdeDecode` are compile errors.

A hook reads numbers as the pull reader gives them: by token, as an `integer` or a `float` event. A JSON `2.0` is a float event whose text is gone, so a hook cannot apply the integer-field rule (a whole number in any spelling) by itself; `reader.readTyped(T, allocator, serde_cfg)` runs the typed read, which does.
