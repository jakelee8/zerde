# Redesign of the public interface

This plan covers two goals. zerde reads what the common encoders of each format write, and its options and entry points have one shape in every format. Each step under "Order" is one branch.

## Rules that hold in every step

- A read takes each well-formed spelling of a value when the declared type leaves one meaning for it. A write puts out one spelling. A spelling with two meanings is never guessed: the type or the call states which one is meant.
- A strict CBOR read keeps one encoding for each value, so it takes no new spelling. The resumable reads are strict CBOR.
- The bounds on memory, depth and repeated keys stay.
- The kind of the next token selects the spelling. There is no second try. The new branch sits where the read fails today, so the usual spelling pays nothing.
- What a format cannot do is a compile error at the call and not a run-time error.
- What a value means is a serde option, for every format. One that the type states holds for its reads and its writes alike. The config of a format holds its syntax and its limits.
- A serde option about lists, maps or bytes that a type states (`deny_null_lists`, `bytes`) reaches the type's own fields or payloads, through optionals, arrays, lists and sorted maps, up to the next struct or union. That one has its own `serde`. So the rule of a type is read in one place, and no type around it changes it.
- Breaking changes are entries under `### Breaking` in `CHANGELOG.md`. Old names go in the same change.

## Decisions

| Subject | Decision | Reason |
|---|---|---|
| `null` for a list or map | Read as empty | Go writes null for each nil slice and map. `?[]T` keeps the two apart for a program that needs it |
| Bytes in JSON | No default encoding | Encoders disagree (base64, base64url, a list of numbers), and a wrong guess gives wrong data without an error |
| Times and native items in `Value` | Two variants, `timestamp` and `native` | A time has a meaning in every format. An ObjectId has none outside BSON |
| `max_items` | No bound by default, in every format | Memory grows in proportion to the input, so a bound on bytes bounds it |
| Package | Keeps the name `zerde`. The fingerprint changes with the first release of the fork, and not before | Nothing is released, and it is open whether the original takes the changes or is still maintained |

# Part 1: read what other encoders write

## 1. Unions in every format

**Design.** The declaration `supports_unions` goes. The tagged form is the one that serde, Go and `std.zon` share: a variant without a payload is its name, and any other is a map of one entry. The existing walk writes and reads it with calls that every self-describing format has (`beginStruct`, `beginStructField`, `emitString`, `peekKind`, `beginObject`, `nextObjectField`). What is missing:

- **Member start.** YAML has only `beginStructFieldValue`. The struct walk and the union walk start a member through one function, `beginMember(serializer, T, name, Field, value)`, which picks the call that the format has.
- **Names in ZON.** `std.zon` writes a variant without a payload as an enum literal (`.A`). A serializer may declare `emitName(name)` for a name that a type states. ZON writes `.name`. For any other format the walk calls `emitString`. `emitEnum` of ZON uses it too. The ZON reader takes a literal and a string already (`peekKind`, `readStringShort`).
- **TOML.** Whether a union is a table depends on its value, and the writer decides at compile time which members are tables. So a union that is a member or an item is written inline: `shape = { Circle = { r = 1 } }`. A union with a payload at the root is a table with one member. One without a payload at the root is `error.TomlInvalidTopLevelType`, as any scalar is. `serializeSequence` becomes `serializeWhole(T, value, cfg) !bool`, which the walk calls for a list, an array and a union, so that a format can write such a value in its own way. `InlineSerializer` writes it.
- **Binary format.** It has no names. A union is the number of its tag, as an enum is its number there, and then the payload. The reader takes the tag with `readEnumTag`. A new variant goes at the end or has a stated number, as with an enum. An untagged union stays a compile error, because the input does not state a kind.
- **Untagged unions** then work in each self-describing format. MessagePack, BSON, TOML, YAML and ZON get `peekIntegerFits`, which looks at the head byte or the node. ZON also gets `emitFloatAsFloat`, because it writes `2` for `2.0`.
- **ZON's `.{}`.** It is an empty list and an empty struct. A format states that the two are one text, and the plan of an untagged union refuses a list variant beside an object variant there (compile error). In a union with one of the two, `.{}` goes to that variant.
- **Enums that are numbers.** MessagePack writes every enum as its number. So there an enum in name form takes the kinds string and integer in an untagged union.
- **A union in CBOR.** Its map states its one entry in a write that is not deterministic too, because serde reads a union over ciborium from such a map only.

**Refused.** A second entry in the map (`error.LengthMismatch`), an unknown name (`error.InvalidEnumTag`), and an integer key in a format without integer keys (compile error), as in CBOR and JSON.

## 2. `null` as an empty list or map

**Applies to** `[]const T`, `SortedMap` and `ByteString`, when the field is not optional. Go writes a nil `[]byte` as null too. It does not apply to text, which no common encoder writes as null when it is empty, to `[N]T`, or to a struct.

**Design.** The functions that begin a list or map read the head once and say what they found:

- `beginList() !ListStart`, where `ListStart` is `union(enum) { none, items: ?usize }`. `none` means that a null was taken. `beginArrayLen` calls it and gives `error.UnexpectedType` for `none`.
- `beginMap() !bool`, false when a null was taken. `beginObject` calls it in the same way.

Each format has one arm for null in the switch that refuses any other head. The typed layer makes the empty value and checks `min_len`. A field default is not used: the input stated a value. An untagged union does not change: null goes to its variant without a payload, or is refused.

For `ByteString` the null comes from `readByteItem` of item 3.

A strict CBOR read refuses null there as today, because empty would have two encodings.

**A schema or a call can refuse it.** In a JSON merge patch (RFC 7396) null means "remove this value", so an empty list would be wrong data without an error. The serde option `deny_null_lists` stands next to `deny_unknown_fields`, and the call goes before the type, as there. With it, null for these types is `error.UnexpectedType`.

- A type states it for what the rule at the top gives, a tagged union for its payloads too. The call states it for every type that it reads, a list at the root included.
- The formats do not know the option. They say `none`, and the typed layer refuses where it would make the empty value: of a list, of a sorted map and of a `ByteString`. So the usual spelling pays nothing.
- A strict CBOR read refuses null with or without it.

## 3. Bytes as a list of integers

**Applies to** `[N]u8` and `ByteString` in each self-describing format.

**Design.** One call of the protocol reads the head of a byte field once and says what it found. It takes the place of `readByteToken` and `readByteTokenMax`:

```zig
/// `max` is the field's `max_len`.
fn readByteItem(self, allocator, comptime max: usize) !ByteItem
const ByteItem = union(enum) { bytes: StringToken, list: ?usize, none };
```

`bytes` is the byte string, or the text of a format without byte strings. `list` says that an array has begun, with its length when the format states it. `none` says that a null was taken. Each format switches on the head or node that it reads today, so the usual spelling costs no second look:

| Format | Function that changes | New arms |
|---|---|---|
| CBOR | `readBytes` behind `readByteToken` (`cbor.zig`) | major 4, null, and tag 64 around a byte string. Refused in a strict read |
| MessagePack, BSON | `readBytes` | array, null |
| JSON | `readByteToken` (`json.zig`) | `[`, `null` |
| ZON | `readByteToken` (`zon_read.zig`) | array, null |
| TOML, YAML | `readString` of `document.Deserializer` | array node, null node |
| Binary format | `readByteToken` | none |

The dynamic read keeps `readBytes`.

The typed layer reads the items of a `list`, in one function `readByteList`:

- Each item is read as a `u8` field is, so `256` is `error.IntegerOverflow` and `"x"` is `error.UnexpectedType`.
- `[N]u8` is filled in place. A count other than `N` is `error.LengthMismatch`, and `none` is `error.UnexpectedType`.
- `ByteString` is read into one allocation of its exact length. Where the format does not state the length, the items are counted first, on a copy of the reader's state. The copy holds no memory of its own, since a list of numbers records no key.
- The count stops at the smaller of `max_len` (`error.LengthOutOfBounds`) and `max_string_len` (`error.StringTooLong`), as the length of a byte string does.

**Memory of a wire read.** The size functions do not change. A byte string is charged its `max_len` or `max_string_len`, and at most the input when `max_input_bytes` is stated. A list obeys the same two limits, takes at least one byte of input for each item, and is written once at its exact length.

In JSON a field reads a list whatever the encoding option says, because a list has one meaning. An untagged union goes by the kinds of its variants (item 11). Tag 64 is what cbor-x writes for a `Uint8Array`.

## 4. `zerde.Timestamp`

**Type.** `pub const Timestamp = struct { nanoseconds: i96 }`, counted from 1970-01-01T00:00:00Z without leap seconds. It is one integer, so no value of it is invalid. `std.Io.Timestamp` has the same field. It is a type of its own so that a struct that holds the std type keeps its form.

It holds more than any form does. So two functions are the only way between it and seconds with nanoseconds, and no format casts by itself:

- `split() error{TimestampOutOfRange}!struct { seconds: i64, nanoseconds: u30 }`
- `join(seconds: i64, nanoseconds: u32) error{InvalidTimestamp}!Timestamp`, which refuses 1,000,000,000 nanoseconds and more. Every `i64` of seconds fits an `i96` of nanoseconds.

**Forms.**

| Format | Writes | Range of a write (`error.TimestampOutOfRange`) | Also reads |
|---|---|---|---|
| CBOR | tag 0 with text | years 0000 to 9999 | text without a tag, tag 1 with an integer or float |
| CBOR, deterministic | text without a tag | the same | a strict read takes nothing else |
| MessagePack | extension -1, the shortest of its three forms | seconds in an `i64` | the other two forms, text |
| BSON | datetime | milliseconds in an `i64` | text |
| TOML | offset date-time | years 0000 to 9999 | text |
| JSON, YAML, ZON | text | the same | |
| Binary format, wire layout | seconds as `i64`, nanoseconds as `u32` | seconds in an `i64` | |

- **Text** is RFC 3339, written as `2026-12-24T19:26:20.5Z`: UTC, `T` and `Z` in capitals, no zeros at the end of the fraction, and no fraction when it is zero. So one instant has one text. A read takes any offset, `t` and `z`, and a space for the `T`. A strict read takes only the written form, and any other is `error.NonDeterministicEncoding`.
- **A read takes a text of at most 64 bytes,** counted after unescaping, and refuses a longer one (`error.InvalidTimestamp`). The digits of a fraction have no bound of their own, so without one a read would need memory for a text of any length.
- **A deterministic CBOR write puts out no tag.** The strict encoding of the library has none, and `verifyStrict`, `canonicalize`, `Raw`, `Render` and a strict read by an older schema all rest on that. The type of the field says that the text is a time.
- **A number without a tag is refused**, because it can be seconds or milliseconds.
- **Nothing is rounded on a write.** A time with a part below a millisecond is `error.InexactTimestamp` in BSON. `Timestamp.floor(.millisecond)` is the caller's way to state the loss.
- **Refusals of a read.**
  - A date that does not exist, a leap second (`:60`), a bad length of the MessagePack extension, and a tag 1 float that is NaN or infinite are `error.InvalidTimestamp`.
  - A tag 1 number whose seconds do not fit an `i64` is `error.TimestampOutOfRange`. A float gives the nearest nanosecond.
  - A digit other than zero after the ninth of a fraction is `error.InexactTimestamp`, except in TOML.
- **TOML has rules of its own**, which its parser applies: the seconds can be left out, and digits after the ninth are cut off, as its specification says.

**Structure.** One file, `src/timestamp.zig`, holds the type, `split`, `join`, the text form both ways and the calendar arithmetic. A format has `readTimestamp` and `emitTimestamp` only when it has a native form. For the others the walk uses the text.

**`?Timestamp` and the kind of a value.** `peekKind` keeps its errors for tags and extensions. Each format with native items gets `atNative() bool`, which looks at the head. Two places call it: the null check of an optional whose child is a native type, and the dynamic read of item 5.

**Other layers.** The wire form is `extern struct { seconds: i64, nanoseconds: u32 }`, and `wire.fromWire` checks it with `join`. The resumable read collects the text in a buffer of its longest written form. As a map key and as a variant of an untagged union the type is a compile error.

**TOML.** The parser reads the four date-time kinds into a new node, `datetime`, with its text and its kind. So a date in a member that no field declares no longer refuses the document. The three local kinds name no instant, and a `Timestamp` field refuses them (`error.UnexpectedType`). Item 5 has a type for them.

## 5. Native items, and the dynamic `Value`

**Field types.** Each carries its format, as `cbor.Raw` does. In another format it does not compile.

| Type | Holds |
|---|---|
| `bson.ObjectId`, `bson.Decimal128` | 12 and 16 bytes |
| `bson.Element` | an element of any type: its type byte and its payload |
| `msgpack.Ext` | an extension: its type and its data |
| `toml.Local` | the text of a local date-time, date or time |

CBOR needs none: `cbor.Raw` holds a tagged item. As a map key and as a variant of an untagged union each is a compile error.

**`Value`** gets two variants:

```zig
timestamp: Timestamp,
native: Native,

/// An item that only its own format can write.
pub const Native = union(enum) {
    cbor: Bytes, // as `cbor.Raw`
    msgpack: struct { type: i8, data: Bytes }, // as `msgpack.Ext`
    bson: struct { type: u8, data: Bytes }, // as `bson.Element`
    toml: Bytes, // as `toml.Local`
};
```

- The format is the tag of the union, so an item without a format cannot exist. Its bytes are a `value.Bytes`, whose `allocated` flag tells `deinit` whether to free them, as for `Value.string`.
- A CBOR tag 0 or 1, a MessagePack extension -1, a BSON datetime and a TOML offset date-time are read as `timestamp`. A malformed one is an error. The instant is kept, and its spelling is not.
- Any other tag, extension or element type is `native`, checked as a skipped item is. CBOR bignums are among them. So is a BSON binary whose subtype is not 0 or 2, such as a UUID, because `bytes` would lose the subtype. Subtype 2, the old form of 0, is read as `bytes` and written as 0.
- A write in another format is `error.NativeValue`. A text format writes a `timestamp` as text.
- A write in the item's own format checks it, whatever made it, as a `Raw` is checked. What is not one item of its kind is `error.InvalidNative`, and so is a type that `Value` has another variant for:
  - `cbor`: one well-formed item that starts with a tag. The containers around it count for the nesting limit. A deterministic write refuses the tag (`error.UnexpectedTag`), as it does in a `Raw`.
  - `msgpack`: any type but -1.
  - `bson`: a payload that `skipElement` takes to its last byte, of a type other than double, string, document, array, boolean, datetime, null, int32, int64 and binary of subtype 0 or 2.
  - `toml`: a text that the TOML parser takes whole as one of the three local kinds.
- So a MongoDB document can be read, inspected and written back as BSON. To convert it to JSON, the program first replaces the ObjectIds, since only it knows the form that its reader expects.

## 6. YAML that other writers put out

**Adds** plain and quoted scalars over more than one line, the block scalars `|` and `>` with their indentation and chomping indicators, flow mappings, flow collections over more than one line, a scalar key after `? `, and the tag `!!binary` before a scalar. Anchors, aliases, every other tag, directives, a second document, a pair inside a flow sequence and a collection as a key stay refused.

A scalar or a flow collection may stand on the line of `---`, where PyYAML puts a root one with `explicit_start=True`. A block collection starts on a line of its own.

**Structure.** `loadLines` splits the whole input before the parse. It drops blank lines and comments, and refuses tabs, before it is known whether a line is part of a scalar. Those rules are wrong inside a scalar. So the list of lines goes, and a cursor with one line of lookahead takes its place:

- `current: ?Line` is the line at hand. `advance()` finds the next line with content, and applies the rules for comments, tabs and markers.
- `advanceRaw(min_indent)` gives the next physical line of a scalar. It applies none of those rules but the markers and the control characters.
- A sequence item rewrites `current`, as it rewrites its list entry today.

This also saves the memory of the list. Errors keep their names, but of two faults in one document the first one is now reported.

**Rules**, from YAML 1.2.2:

- A line break inside a plain or quoted scalar is a space, and `n` blank lines are `n` line breaks. White space around the break goes. A `\` at the end of a line in a double-quoted scalar joins the lines.
- A plain scalar goes on while a line is indented more than its parent and no comment ended it. The whole text is then classified, so a folded text can still be a number, as the specification has it. `: ` in a later line is `error.UnexpectedToken`.
- A block scalar takes its indentation from its first line that is not blank, or from its indicator, which counts from the parent's column. The root hands a block scalar column 0, not the -1 of sections 8.1.1.1 and 9.1, because PyYAML, go-yaml and js-yaml count from 0 and the letter would give a wrong value without an error. `>` keeps the breaks around lines that are indented more.
- A line of a flow collection is indented more than its parent. Each collection counts for the nesting limit.

`!!binary` is base64 text, which PyYAML and go-yaml write for bytes. The parser decodes it, without its white space, into a node of the kind bytes. A byte field and a `Value` take it, and a text field refuses it. Text that does not decode is `error.InvalidBytes`. The variant of bytes in an untagged union takes the kind string in YAML, and there also a `!!binary` node. A key with the tag stays refused.

A string is built once, and its bytes come from the input once, so the bound on memory stays.

## 7. A struct by position

**Design.** A type states `serde = .{ .struct_repr = .array }`, next to `enum_repr` and `union_repr`. It is then written as an array of its fields in declaration order. It is read from such an array, and also from a map with its names, because each has one meaning. A strict read takes only the array. A type that does not state it refuses an array, since the order of its fields is no contract.

- The array holds exactly the declared fields. Another count is `error.LengthMismatch`.
- A null optional is null in the array. The policy `.absent` and a nested optional tell an absent field from null, which an array cannot, so they are compile errors on such a type.
- `omit_null_fields`, `extras`, `field_order`, `declared_in_order` and integer keys are compile errors when the type states them. An option of the call reaches many types, so it does not apply to this one.
- As a variant of an untagged union the type takes the kind array only. It collides with a list variant, as two lists do.
- The walk uses only the array calls, so it works in every self-describing format. The binary format writes a struct by position already and ignores the option. In TOML the value is inline, and a null in it is `error.TomlNullUnsupported`, as in a list. At the root, BSON and TOML refuse it as they refuse a list.
- `reflect.structRepr(T)` tells a generator. A Zig tuple stays a compile error: a struct of this kind reads what serde writes for one.

## 8. to 10. Smaller readings

- **8. BSON.** An integer field takes a double that is whole and at most 2^53 from zero, through a `readInt` of its own. JavaScript has no other way to send such a number. `1.5` and 2^53 + 2 stay `error.UnexpectedType`.
- **9. MessagePack.** A struct skips a member whose key is no text, as CBOR does. `nextObjectFieldIndex` reads such a key with `skipKey`, which gives what the check for repeated keys compares. `deny_unknown_fields` refuses it as an unknown field.
- **10. JSON.** One byte order mark before the text is skipped, as RFC 8259 section 8.1 allows. Offsets in diagnostics count its bytes. `json.canonicalize` takes it. `json.verifyCanonical` refuses it.

# Part 2: one shape for options and entry points

## 11. Bytes in JSON

**Design.** The choice is the serde option `bytes`. `json.ReadConfig.bytes` and `json.WriteConfig.bytes` go. When the type states the choice, its reads and writes cannot differ. When the calls state it, neither can leave it out. `BytesEncoding` gets a fourth value, `list` (an array of integers), moves to `meta.zig` and has no default.

- **Where it is stated, first one first:** for a field by the call, for a field by the type, by the type, by the call. So the choice of the call fills in for the types that state none. It never replaces the choice of a type, because the type's format would then be wrong without an error: a JOSE key states `base64url`, and a message that holds it states `base64`. `rename_all` has the same order today. A field option applies to `[N]u8`, `ByteString` and an optional of one. For the items of a list and the values of a sorted map it goes in `.elem`, as bounds do. It is a compile error on another type. A choice also passes a pointer to one value.
- **A string literal is text** in every format, in a write and in a read, and needs no choice. Its type, `*const [N:0]u8`, is read from a text of exactly N bytes.
- **No choice is a compile error,** which names the field and the option, when the format needs one. JSON says so by a declaration of its reader and its writer. Other formats have one form for bytes, so they do not look at the option.
- **The typed layer hands the choice to the format** as a compile-time argument of `readByteItem` and `emitBytes`. The JSON reader and writer keep no encoding in their state, and the run-time switch goes.
- **A read** with `list` takes only a list. With another choice it takes that encoding, and a list too (item 3).
- **`list` is an array to every rule.** In JSON a variant of bytes in an untagged union has the kind array under `list` and the kind string under another choice. TOML, YAML and ZON have no byte strings either and do not look at the choice, so there it is a string. `untagged.plan` sees the choice, because it comes from the union or from the call and never from the struct around the union. `reflect.variantKinds` takes the format as its first argument. Each format states in one `form` of its namespace, which its reader and writer types repeat, what a plan depends on: whether there are byte strings, whether the choice of bytes counts, whether enums are numbers and whether the two empty containers are one text. TOML and YAML state none of these. A format without names declares `has_no_names`, so it states no kinds and has no untagged union. Under another choice a list does not go to the variant of bytes, although a field of that type would read it. The writers count the array for the nesting limit, as the dynamic write does.
- **A base64 read takes both alphabets, with or without padding.** The texts differ only in `+/` against `-_` and in `=`, so each has one meaning. The decoder is that of `std.base64` without padding, with both alphabets in its tables. The `=` are cut off after a check of their count. The write uses the stated form.
- **Writers without a schema** have no serde config, so the choice is an option of their own: `json.valueWriter`, `resumable.Render` and `value.serializeWith` (item 14). It is a compile-time parameter of `ValueWriter`. Zig analyses a method only when it is called, so `writeBytes` and `writeEvent` are the compile error, and a writer that has no bytes states nothing. `Render` needs the choice always.
- **The encoder of a hook** gets the choice from the serde config that reaches the hook's type. It is a compile error only in a hook that writes bytes.
- **A dynamic `Value`** can hold bytes, so each write of one to JSON needs the choice. `value.serialize(zerde.json, ...)` without options is a compile error that names `serializeWith`. `value.serializeWith(allocator, zerde.json, writer, value, .{ .bytes = .list })` states the choice, and with `.canonical = true` it writes canonical JSON, so `value.serializeJsonCanonical` goes. `bin/zerde-transcode.zig` passes `list`, which is what its usage text promises.

## 12. Order of map keys

`json.WriteConfig.sort_keys: bool` becomes `key_order: enum { written, cbor }`, `written` by default. An enum names its order, so no reader of a call can take it for a lexicographic one. A repeated key stays an error in both.

## 13. One `Limits`

```zig
pub const Limits = struct {
    max_input_bytes: usize = 16 * 1024 * 1024,
    max_depth: usize = 128,
    max_items: usize = std.math.maxInt(usize),
    max_string_len: usize = std.math.maxInt(usize),
};
```

Each `ReadConfig` has `limits: Limits = .{}` in place of its own copies. Each limit works in each format, so none is dropped in silence. MessagePack, BSON, ZON, TOML, YAML and the binary format gain the ones they lack:

- **Items** count as in CBOR: every value, containers included, and every key. The binary format has no keys and counts every value that it reads.
- **Depth** is a lower number for the bound of 128 that each format has, at the places where that one holds. In TOML these are the arrays and inline tables of the parser, and each table that a read opens.
- **String length** counts the decoded bytes of a text, a key or a byte string. Of a native item that a `Value` or a field keeps, the data of a MessagePack extension other than a timestamp, of a BSON binary and of a TOML local time counts whole, as a byte string. Any other counts string by string, as in item 16: each text and byte string inside a CBOR tag, the pattern and the options of a BSON regular expression, the code and the keys of a BSON code with scope. An item of a fixed size, such as an ObjectId, does not count.
- **Input bytes** bound what is read from a reader or a stream, and `wire.decode` applies them too. A slice is in memory already.

The default and the upper bound of a limit are read from `Limits` in one place, for the readers and for the sizes. A `max_depth` above 128 is a compile error in both.

A limit that a call does not name has its default. What a read of a whole input does without a name depends on the limit: the depth is checked in every read; items are counted only when the call names `max_items`, except in TOML and YAML, which count them in every read; JSON, CBOR, TOML and YAML compare `max_string_len` in every read, and MessagePack, BSON, the binary format and ZON only when the call names it; a read from a reader applies `max_input_bytes`, named or not. In TOML and YAML one check where a string enters the document counts its decoded bytes and reports the first string that is too long; a parser compiled for each config would be a second copy in a program with several configs.

A ZON read from a reader takes the common default. A ZON slice has a fixed bound of 128 MiB inside `zon_read.zig` and no other, because Zig's parser uses 32-bit indexes.

## 14. A dynamic write with options

`value.serialize(Format, writer, value)` stays, and `value.serializeWith(allocator, Format, writer, value, format_cfg)` takes the options of the format. JSON has its two of item 11, canonical JSON and the encoding of bytes. The others are deterministic CBOR and the indentation of YAML. An option that a dynamic write cannot follow is a compile error.

## 15. Wire entry points

- **Sizes.** `wire.sizes(mode, T, serde_cfg, format_cfg) Sizes` takes the place of six functions. Item 16 corrects what it computes. `mode` is `union(enum) { whole: type, resumable, stream }`, where `whole` holds the format. `Sizes` has `output`, `scratch` and `total()`.
- **One write into the layout.** `wire.toWire(T, allocator, memory: Memory, value, dest: *Wire(T))` takes the place of `toWire` and of the private write that copies. `Memory` holds the base and the regions that a span may name. It gets `spanOf(bytes)`, the inverse of `resolve`, which refuses bytes outside the regions (`error.OffsetOutOfRange`). `wire.spanOf`, which knows only the base, goes. Today a string outside the region gives a span past its end and no error.
  - Text, byte strings, `Raw` items and lists of scalars that lie in a region are named where they are. Any other is copied into the allocator. The spans of what is allocated go through `Memory.spanOf` too, so each span of the result resolves in `memory`, whatever the caller passes.
  - The write refuses what the other writes refuse: text that is not UTF-8, a `Raw` that is not one item, a `SortedMap` that is out of order, a `Timestamp` out of range, and more than 128 open containers (`error.WireNestingTooDeep`). So a program that reads the layout can rely on the same facts whether `decode` or `toWire` made it. Bounds and a `check` are not applied, as in the other writes.
  - Memory is what the allocator gives (`error.OutOfMemory`). `wire.sizes(.resumable, T, serde_cfg, cbor_cfg).output` is enough for a value whose strict CBOR frame a resumable read with that config accepts: that read allocates the same lists, and copies at least the same texts, byte strings and `Raw` items. The bounds of the type alone are not enough, because the size also rests on each limit of the config: `max_depth`, `max_items`, `max_string_len` and `max_input_bytes`. The document of `toWire` states this. `wire.sizes(.resumable, ...)` is a compile error for a type with a `json.Raw`, which no CBOR read takes. After an error `dest` is not to be used.
  - `WireSink` holds only the `Memory` and the arena, because the base is in the `Memory`. The CBOR and JSON deserializers get a typed field for `Hooked`, `wire_memory: ?*const wire.Memory = null`, which the pull reader hands on. Without one, `Hooked` is `error.OffsetOutOfRange`. `user_data` stays as a word for a program's own hooks, and no code of the library reads it. A caller that still sets the base there gets that error, and no wild address.
  - A struct's extras are checked by the function that the write of their format checks them with, with the declared keys of the type and inside the struct's own container.
  - A wire read places a declared default with this write, so a default that the read can place is one that the write takes: anything else, an empty `Raw` or a text that is not UTF-8 among them, is a compile error where a wire read of the type is compiled, made by the same checks. An optional field states an absent item with null. So a read never blames the input for a default, and `toWire` needs no second way to place one. A typed read keeps every type.
- **One decode.** `wire.decode(Format, T, output, scratch, base, input, serde_cfg, format_cfg) !Decoded(T)` is what `decodeInto` is today, and the form with one arena goes. The size of each buffer is a field of `wire.sizes`. A caller with one buffer cuts it at `output`.
- **Moving a decoder.** Three parts of the state hold an address inside it: the region list and the arena of `ResumableIn`, the sink and the allocator of `Reading`, and the allocator of `chunk.RawScan`. None of them is stored any more. `ResumableIn` stores the output slice, the base and the number of bytes used, and makes the rest at the start of each `feed` and `finish`. The functions of `RawScan` take the allocator as an argument. `init` returns the value. The bytes used are written back after each call, also after an error. `resumable.Decoder` is a small wrapper around `Reading` that stores the caller's allocator, which lies outside the state. So it keeps `init`, `feed` and `finish` as they are, and can move as today. The output stays where it is, so slices of it may be stored. A compile-time check refuses an `Allocator` or a pointer to an arena in the state type. A test moves the state between every pair of chunks, cuts inside a `Raw` included.
- **Names.** `zerde.chunk` is no longer public. `gather.Ref` is the one name of the gather reference. `resumable.Reading` takes an enum in place of `positions: bool`.

## 16. A sorted map is a kind of its own

**Why.** A walk that takes a `SortedMap` for a list of its entry structs counts a container that no read opens, so its size is too small at the last level of `max_depth` and its compile errors can fail to come. It drops the `.elem` bounds of the map, which each read applies to the values, and it lets a call name a field of the entry, which no read looks at.

**Design.**

- `reflect.Kind` gets `sorted_map`. `SortedMap.Entry` loses its marker and its `serde`, and is a plain pair. The switches over a kind in `wire.zig` name each kind and have no `else`, so a walk that forgets the map does not compile. `isSortedEntry` goes, and `isSortedMap` goes from `wire.zig`. The layout of a map does not change. `wire.describe` gives the new kind as a node like that of a list: its `element` is the pair, and the span at offset 0 counts the pairs. `docs/schema.md` lists the kind.
- What a type holds is stated once, in `reflect.inside(T, hooks)`: the type and the role of each value inside a value of `T`. The roles are `item`, `field`, `payload`, `key`, `value` (of a map) and `target` (of an optional or a pointer). `hooks` says which hooks end the walk: that of a read, that of a write, or either, because a type can declare one alone and is walked as usual in the other direction. An extras field is marked. It takes no config, so the check of the options can use it before an option is read.
- `reflect.children(T, bounds, cfg)` adds the bounds, for a walk that either hook ends, and leaves out an extras field. The items of a list and the values of a map have the `.elem` bounds, a field and a payload have their own, the target of an optional has those of the optional, and a key has none. What belongs to a struct alone, such as the default of a field, comes from `reflect.fields`, which is a compile error for a sorted map, as for a packed struct.
- `reflect.levels(T)` is 1 for a kind that opens a container and 0 for any other: a list, an array, a struct, a sorted map and a tagged union with a payload open one. An optional, an untagged union and bytes open none. `untagged.unionDepth` goes.
- Each walk that goes from a type to the types inside it uses one of the two, and `reflect.levels` where it counts levels. `children` serves the five walks in `wire.zig` (`typedOwned`, `rebuildOwned`, `checkBytes`, `assertStreamChecks`, `holdsStreamText`) and `rebuild` behind `fromWire`, which takes the fields of a struct from the struct itself, since it rebuilds an extras field too. A struct by position (item 7) is a struct to all three: `inside` gives its fields with the role `field`, `children` their bounds, and `levels` is 1. Only the form on the wire differs, which `structRepr` tells and the untagged plan reads as an array. `inside` serves `reachable` in `meta.zig`, with the hook of its direction, and `longestKey` in `resumable.zig`. `memberType` finds no member in a map, so an option that names only `entries`, `key` or `value` of a map is a compile error. The frame count of `resumable.zig` counts steps of the read and no levels, and has a case for the map already, so it stays. The typed read takes the bounds of an item and of a map value from the same place (`meta.elemBounds`), so the size and the read cannot apply different ones.
- One function, `rawLimit`, gives the most bytes of a `Raw` item, for the size and for the read. In a resumable read it is the smaller of `max_len` and `max_string_len`, which that read applies. In a whole read it is the smaller of `max_len` and `max_input_bytes`, because that read applies `max_string_len` to each string inside the item and not to the item. Where the size charges the item, it is a compile error when neither is stated: in a lenient CBOR read, a JSON read and a resumable read. A strict whole read keeps nothing of the item, so its size needs no bound. `max_string_len` does not bound an item in a whole read: a `cbor.Raw` that is a map of 2,000 short keys is longer than 64 bytes and is read with `max_string_len = 64`.

# Part 3: the fork on its own

`README.md` and `CHANGELOG.md` say what differs from the original and that the project goes its own way. The licence notice stays. With the first release, the version and the fingerprint in `build.zig.zon` change: Zig's documentation asks a fork of a maintained project for a new fingerprint.

# Order

Each step is a branch with its own review. The list names the main files. A step changes every file that its items reach.

| Step | Items | Main files |
|---|---|---|
| A | 1, 2, 3, 9, 10 | `typed.zig`, `untagged.zig`, `document.zig`, and each format's reader and writer |
| B | 11, and from 14 `value.serializeWith` with the choice of bytes and canonical JSON | `json.zig`, `typed.zig`, `meta.zig`, `untagged.zig`, `reflect.zig`, `resumable.zig`, `value.zig`, `bin/zerde-transcode.zig` |
| C | 4, 5, 8 | `timestamp.zig`, `value.zig`, `typed.zig`, `typed_resume.zig`, `untagged.zig`, `reflect.zig`, `document.zig`, `wire.zig`, and the readers and writers of the formats |
| D | 6 | `yaml_read.zig`, `document.zig` |
| E | 7 | `typed.zig`, `typed_resume.zig`, `untagged.zig`, `meta.zig`, `reflect.zig` |
| F | 16 first, then 12, 13, the rest of 14, 15, and the option `deny_null_lists` of 2 | the configs, `meta.zig`, `typed.zig`, `reflect.zig`, `sorted.zig`, `value.zig`, `wire.zig`, `resumable.zig`, `chunk.zig`, `cbor.zig`, `json.zig` |
| G | part 3 | `README.md`, `CHANGELOG.md` |

D can run beside B or E once A has merged. C and F change `document.zig` or the config of YAML too. The others follow one another, because they share `typed.zig`.

Each step corrects what it makes false in `docs/`, `README.md`, `CHANGELOG.md` and the usage texts. F removes the items (b) and (c) of `plans/api.md` and (e) of `plans/streaming.md`, which it completes. The last step deletes this plan.

# Acceptance

For every step:

- Each new spelling has a fixture that a real encoder wrote. The test names the encoder, its version and the call that wrote it. The encoders are Go, serde_json, ciborium, toml-rs, rmp-serde, PyYAML, msgpack-python, cbor2, pymongo, `std.zon`, and the npm packages bson and cbor-x. The repository holds the bytes and does not depend on an encoder.
- Each new branch and each refusal has a mutant, and all mutants are killed.
- The four test modes, the examples, the transcoder and the benchmark build pass.
- No benchmark of a usual spelling is slower outside its noise, counted in instructions when the host is busy. A TOML or YAML parse is the exception, by the checks of item 13.

For single items:

- **1.** One union type with each kind of payload goes through every format and back. `std.zon` and serde read what zerde writes.
- **2.** With `deny_null_lists`, stated by the call and by the type, each format refuses null for a list, a map and a `ByteString`, also below a list, and still reads it into an optional.
- **3.** A wire read of the largest list of bytes fits the unchanged size, with each of `max_len` and `max_string_len` as the only limit, and with `max_input_bytes` below a `max_string_len` that no input reaches. A size for a byte string needs one of the first two, so it does not compile with `max_input_bytes` alone.
- **4.** Every form at the edges: year 0000 and 9999, one nanosecond, a negative time, each of the MessagePack forms. The resumable read gives the result of the whole read at every cut.
- **5.** A document with every BSON element type comes back with the same types and values. The width of an integer and the old binary subtype 2 are not kept, as now. Each check of a native item has a wrong item that a write refuses.
- **6.** The source is the YAML test suite (`yaml/yaml-test-suite`, release `data-2022-01-17`, MIT). A case counts when its event list holds no anchor, alias, tag but `!!binary`, second document or collection as a key, and its text no directive. Each such valid case with a JSON file gives that JSON, and each invalid one is refused. The cases that count are committed under `tests/corpus/yaml_suite/` with the licence. Those where zerde differs on purpose are listed with the reason.
- **11.** A type that states `base64url`, inside a message whose call states `base64`, keeps its form in the read and in the write. A type with a byte field and no choice does not compile (`tests/compile_fail/`). A hook and a value writer without bytes compile without a choice.
- **15.** What `toWire` writes gives the same value back through `wire.fromWire` with the same `Memory`, for a value inside the region, one outside and one that is half in each. An allocator outside the regions is `error.OffsetOutOfRange`. The largest value that each limit of the config allows, with nothing of it in a region, fits the size for the resumable read. `bench-wire` measures `toWire` against the way through CBOR and against `toWire` of today.
- **16.** The read is the judge of a size. A test builds the largest value that the bounds and the config allow, for a type of each kind inside each kind, at the root, at the last level of `max_depth`, with `.elem` bounds and a validator, and with a `Raw` of many keys. Each read (whole strict, whole lenient, resumable, stream) takes the frame in a region of exactly its size. A size is an upper bound, so this test does not show one that is too large. The exact figures in `tests/wire_sizes_tests.zig` do: they do not change for a type without a sorted map and a `Raw`, and each of these two gets figures of its own, worked out by hand. These do not compile (`tests/compile_fail/`): `StreamResumable` of a map at the root whose values are structs with a text and a `check`, with `max_depth = 2`; an option that names only `entries`, `key` or `value` of a map; and the size of a lenient whole read of a `Raw` without `max_len` and `max_input_bytes`. A type with a decode hook only is written with an option of the call that names a field of a struct inside it, and a misspelled option in that struct does not compile.

# Rejected

- **An option in each read config that refuses null.** Six formats would hold one rule, and each reader would need it as a compile-time parameter.
- **A second function that writes the layout and copies.** The caller would choose between two, and one of them can give a span outside the region.
- **A flag for each format that says which unions it can write.** The walk needs no such list once every format has the calls.
- **TOML tables for unions.** The pass that writes a member would depend on its value, and the reader takes both forms.
- **A null as the field's default.** The input stated a value, and Go means the empty list.
- **Base64 as the JSON default.** It changes the output of existing callers without a message.
- **`Timestamp` with seconds and nanoseconds.** The two fields allow a value with more than a second of nanoseconds, which every use would have to check.
- **A `native` variant alone.** A program could not write a time without choosing a format.
- **A tag 0 in the deterministic encoding.** Every strict check would have to know one tag, and a strict reader without the field would refuse the item.

# Inputs that stay refused

| Input | Written by | Reason |
|---|---|---|
| YAML anchors and aliases | PyYAML and js-yaml, by default, for an object used twice | A short text can stand for a value of exponential size, so a read needs a bound on the expansion. No structure excludes it |
| `NaN` and `Infinity` in JSON | Python `json` | RFC 8259 section 6 has no such numbers |
| `null` for a float field | serde_json and JavaScript, for NaN and infinity | It can stand for three values. `?f64` reads it |
| CBOR `undefined` | JavaScript encoders | Not verified for any default. It is not null in the data model |
| Integer and binary keys in `SortedMap` and `Value` | Go and Python maps | Both types have text keys. A struct reads integer keys in CBOR |
| CBOR bignums, decimals, UUIDs, sets and typed arrays as typed fields | Go, Rust, cbor2, cbor-x | `cbor.Raw` holds them, and a `Value` keeps them as native items |
| A float `1.0` for an integer in MessagePack and CBOR | msgpack-python, when the program holds a float | The format has integers, and its encoders use them |
| A lone surrogate, text that is not UTF-8 | Python, `std.zon` | It has no UTF-8 form. A `ByteString` takes the ZON one |
| YAML tags other than `!!binary` | serde_yaml, for a variant. PyYAML's `yaml.dump`, for Python types | The tag names a type of one program or language |
| A JSON integer beyond `i128` in a `Value` | Python | `Value` has no wider integer. A typed field can be wider |
| The old raw family of MessagePack for bytes | msgpack-python with `use_bin_type=False` | Its bytes are text or not, and only the program knows |
| What the resumable read refuses: unsorted keys, long heads, wide floats, undeclared members | CBOR encoders without a deterministic mode | It reads strict CBOR only, which has one encoding for each value. Its memory is bounded because it keeps no record of keys |
| Several documents in one input | PyYAML `safe_dump_all`, `mongodump` | A caller splits the documents |
