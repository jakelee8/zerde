# Changelog

Version 0.1.0 is a release of the original project. The entries under "Unreleased" are the changes of this fork since then ([Origin](README.md#origin)).

## Unreleased

### Breaking

- `wire.decode`, `wire.encode`, `wire.sizes`, `wire.encodeArenaSize` and `wire.Limited` take `zerde.cbor` or `zerde.json` only, and another format is a compile error that says so. MessagePack, BSON and the binary format compiled, with nothing said about what they did.
- A read or write that a format can never do, where the declared type shows it, is a compile error (see [What a format cannot hold](docs/formats.md#what-a-format-cannot-hold)). Each compiled before and failed at run time, or wrote text that no read takes:
  - a root of a TOML or BSON document that is never a table (`error.TomlInvalidTopLevelType`, `error.BsonRootMustBeDocument`, `error.UnexpectedType`);
  - an `f80` or `f128` in CBOR, MessagePack, BSON or the binary format, in a write (`error.UnsupportedType`) and in a read, which in CBOR, MessagePack and BSON took a narrower number;
  - `cbor.writeInt`, `cbor.writeFloat`, `msgpack.writeInt`, `msgpack.writeFloat` and `bson.encodeInteger` of a value that is no number of their kind (`error.UnsupportedType`);
  - a field name, variant name or enum tag written by name that is not UTF-8 (in YAML, TOML and ZON, for variants in MessagePack, and for variants and tags in BSON), one that is empty or holds a NUL byte in ZON, and a BSON key with a NUL byte in a read. A JSON or CBOR read refuses a name that is not UTF-8 too; it read every value but the one of that name;
  - a TOML write, or a read without a default, of a struct field that takes nothing but null;
  - a number read method of the JSON, binary or MessagePack deserializer given a type of another kind. `error.UnsupportedType` is no longer part of `typed.Error`.
- `wire.toWire(T, allocator, memory, value, dest)` takes a `wire.Memory` and writes into `dest`; it took the base address and returned the value. It names what lies in a region where it is and copies the rest into `allocator`, which a region must hold, so a span can no longer lie outside `memory`. It refuses text that is not UTF-8, a `Raw` that is not one item, a `SortedMap` that is out of order and more than 128 open containers, as the other writes do. `wire.Memory` gets `spanOf` and `listSpanOf`, and `wire.spanOf` is removed. `wire.WireSink` has no `base` field.
- `wire.Hooked` takes the memory from a deserializer's `wire_memory` (`d.wire_memory = &memory`), which a pull reader gives as `wireMemory()`; it took the base from `user_data`. Without one it is `error.OffsetOutOfRange`.
- `wire.Resumable(...)` and `wire.StreamResumable(...)` are made by `init(output, base)`, which returns the decoder; it was set up in place and could not move. `resumable.Reading` stores neither the sink nor the allocator: `init()` returns it and `feed(sink, allocator, chunk)` takes both, and a sink's `fresh` takes only the items.
- `resumable.Reading` takes `resumable.Strings` (`.copied` or `.in_stream`) in place of `positions: bool`. `cbor.GatherRef` is removed: the type is `gather.Ref`.
- A wire read (`wire.decode`, `wire.Resumable`, `wire.StreamResumable`, `wire.sizes`, a read of `wire.Hooked`) of a type with a declared default that no write takes is a compile error: a text that is not UTF-8, a `Raw` that is not one item, an empty one too, a `SortedMap` out of order, a time out of range, extras that a write refuses, or more than 128 containers in the default. State an absent item with null in an optional field. A typed read takes them as before.
- `wire.sizes(mode, T, serde_cfg, format_cfg)` takes the place of `wire.maxArenaSize`, `regionSizes`, `resumableRegionSizes`, `maxResumableArenaSize`, `streamRegionSizes` and `maxStreamArenaSize`. `mode` is `.{ .whole = Format }`, `.resumable` or `.stream`, and the result has `output`, `scratch` and `total()`. A resumable or stream size of a type with a `json.Raw` is a compile error, as the read is.
- `wire.decode(Format, T, output, scratch, base, input, serde_cfg, format_cfg)` returns `wire.Decoded(T)` and takes the place of `wire.decodeInto`. The form with one `FixedBufferAllocator` is removed: cut one buffer at `output`. A failed decode leaves nothing to restore.
- A 64-bit member of a `wire.Wire(T)` is aligned to 8 bytes on 32-bit x86 too, as on every other target; it was aligned to 4 there, so offsets and sizes differed.
- A serde option of a type that its kind does not have is a compile error, such as `struct_repr` on an enum, `enum_repr` on a struct or `deny_unknown_fields` on a union; each compiled and did nothing. So is `union_repr` in a call that reaches no union.
- A dynamic `Value` has a new variant, `uuid`. A CBOR tag 37 and a BSON binary of subtype 4 are read as it, where they were `native`, and one that does not hold 16 bytes is `error.InvalidUuid`, where it was kept. A `native` item of either kind is `error.InvalidNative` in a write.
- `reflect.Kind` has a new value, `uuid`, and `BytesEncoding` a new value, `uuid`.
- A base64 text for a `[N]u8` that has both another length and an invalid character is `error.LengthMismatch`; it was `error.InvalidBytes`.
- A deserializer's `readByteItem` takes the memory for a string that it has to build as an `Allocator` or a `typed.FixedPlace`.
- `reflect.Kind` has a new value, `sorted_map`, which `kindOf` and `wire.describe` give for a `SortedMap`; it was `.@"struct"`. Its `describe` node has no members: `element` is the pair, and the span at offset 0 counts the pairs. `reflect.fields` of a sorted map is a compile error.
- `SortedMap.Entry` has no `serde`. A field of the type `[]const SortedMap(V).Entry` is a list of plain structs, which skip an unknown member; each refused it.
- A field option of a call that names `entries`, `key` or `value` of a `SortedMap` is a compile error; no read or write looked at it.
- The size of a lenient, JSON or resumable wire read charges a `Raw` item by its `max_len` and by `max_input_bytes` (whole) or `max_string_len` (resumable); a whole read used `max_string_len`, which does not bound the item. One with `max_string_len` as its only bound needs `max_len` or `max_input_bytes`, or it does not compile.
- `wire.Error` gets `TimestampOutOfRange` and `InvalidTimestamp`.
- `zerde.Value` has two variants more, `timestamp` and `native`, so a `switch` over it must name them. A dynamic read keeps a CBOR tag, a MessagePack extension and every BSON element type, which were errors (`error.UnexpectedTag`, `error.UnsupportedExtensionType`, `error.UnsupportedBsonType`), and reads a CBOR tag 0 or 1, a MessagePack extension -1 and a BSON datetime as a time. A write of an item in another format is `error.NativeValue`. A `native` item is a `value.Native`: `bytes`, `allocated` and `kind`, which is `.cbor`, `.msgpack` with the extension type, `.bson` with the element type, or `.toml`.
- The binary format writes every field of a struct, in declaration order. A null with `omit_null_fields` or `.optional = .absent` is the byte `00`; it was left out. A `??T` field has a presence byte for each of its two levels (`00`, `01 00`, `01 01 v`); it was left out, `00` or `01 v`, which no read of the type took. `field_order` no longer reorders the fields; the reordered bytes read back wrong. A struct or union with an integer `key` is written, and such a union read; each was a compile error.
- A `resumable.Writer` of a format other than JSON and CBOR is a compile error. The binary format repeated a presence byte or a union's tag behind a full window, BSON gave `error.WriteFailed` for a document longer than the window, and MessagePack, YAML and TOML compiled for some types.
- ZON writes an `f80` or `f128` whose digits do not fit 347 bytes in full, up to some 5,000 bytes; it wrote the text `(float)` without an error.
- A `comptime_float` is written in every format; JSON, CBOR, TOML and YAML did not compile one. One that `f64` turns into infinity or zero is a compile error, except in ZON, which writes it with the digits an `f128` holds, and in canonical JSON, which gives `error.InexactNumber` as before; MessagePack, the binary format, BSON and `cbor.writeFloat` wrote infinity or zero.
- The default CBOR write of a tagged union is a definite map of one entry (`a1`, no break byte), which serde reads over ciborium; it was an indefinite map.
- A byte field (`[N]u8`, `zerde.ByteString`) reads a list of integers, a `ByteString` reads `null` as empty, and CBOR reads tag 64 around a byte string. Each was an error. A strict CBOR read takes none of them.
- A `null` for a list or a `SortedMap` that is not optional is read as empty, except in a strict CBOR read; it was `error.UnexpectedType` or `error.UnexpectedToken`.
- The YAML writer puts out `{}` for a struct without written fields at the root; it wrote nothing, which reads as null. A read takes both for such a struct.
- A struct skips a MessagePack member whose key is no text; it was `error.UnexpectedType`. A JSON read skips one byte order mark before the text; it was `error.UnexpectedToken`.
- The YAML reader takes what other writers put out: plain and quoted scalars over more than one line, block scalars, flow mappings, flow collections over more than one line, a scalar key behind `? `, `!!binary`, and a scalar or a flow collection on the line of `---`. Each was an error. A plain scalar with `: ` in a later line is `error.UnexpectedToken` (it was `error.InvalidYamlIndentation`), and a block sequence or mapping with a tab before it behind `-`, `?` or `:` is `error.InvalidYamlIndentation` (it was read). Of two faults in a document, the first one in the text is reported.
- The YAML reader reads a number prefix in upper case (`0X1A`, `0O7`, `0B11`) and a sign before `0o` as text, as PyYAML writes these strings plain; each was an integer. It reads DEL, which it refused. The writer escapes U+FFFE and U+FFFF.
- `json.WriteConfig.sort_keys` is `key_order`, `.written` (the default) or `.cbor` (shorter keys first, then bytewise), which was `sort_keys = true` and the default: a `json.valueWriter` now writes the keys in the order it is given them. Pass `.key_order = .cbor` for the old order.
- The limits of a read are `limits` of each `ReadConfig` (`zerde.Limits`): `.max_depth`, `.max_items`, `.max_string_len` and `.max_input_bytes` of a config are removed, so `.{ .max_depth = 8 }` is `.{ .limits = .{ .max_depth = 8 } }`. Every format takes all four; MessagePack, BSON, the binary format and ZON gain the three they lacked, and TOML and YAML gain `max_depth` and `max_string_len`. Of a native item, `max_string_len` counts the data of a MessagePack extension, a BSON binary and a TOML local time whole, and each string inside any other.
- A ZON slice has the fixed bound of 128 MiB and no other: a `max_input_bytes` that a call states bounds a read from a reader and no longer a slice, as in every other format. A call that stated a lower limit for a slice loses it, so it measures the slice itself.
- A ZON read from a reader takes at most 16 MiB by default, as every format does; it took 128 MiB.
- How JSON carries byte strings is the serde option `bytes` (of a type, a field, an `elem` or a call) and has no default: `json.ReadConfig.bytes` and `json.WriteConfig.bytes` are removed. A byte field, or bytes at the root, without a choice is a compile error. `.string` is the raw bytes in a string, which was the default. `json.BytesEncoding` is `zerde.BytesEncoding` and has a fourth value, `.list` (an array of integers).
- A base64 read takes both alphabets, with or without padding; each took its own and refused the other (`error.InvalidBytes`).
- Each option of an `elem` comes from the call, else from the type, at every depth. An `elem` of the call replaced the type's whole `elem`, so it dropped the bounds that it did not state.
- A `Bounds` value (the `bounds` that `reflect.fields` gives) as the options of a field or an `elem` is a compile error: the bounds below its `elem` were dropped.
- `json.valueWriter` and `resumable.Render` take `bytes` in their config. `json.ValueWriter` and `json.Encoder` are types with the choice as a comptime parameter, so `writeBytes` and `writeEvent` of a JSON value writer do not compile without one. `resumable.Render` needs it always.
- `value.serialize(zerde.json, ...)` does not compile, since a `Value` can hold bytes: use `value.serializeWith(allocator, zerde.json, writer, value, .{ .bytes = ... })`. `value.serializeJsonCanonical` is removed: its write is `serializeWith` with `.{ .canonical = true, .bytes = .list }`.
- `reflect.variantKinds(T, cfg)` is `reflect.variantKinds(Format, T, cfg)` and tells the kinds as a read of `Format` picks a variant by them.
- A string literal's type (`*const [N:0]u8`) is text in every format, in a write and in a read. MessagePack, BSON and the binary format wrote it as bytes and now write text, which in the binary format is the same bytes. So in MessagePack, BSON, the binary format, YAML, TOML and ZON a literal that is not UTF-8 is `error.InvalidUtf8` (ZON and the binary format wrote it). A read of the type takes a text of exactly N bytes (`error.LengthMismatch` otherwise) and no longer bytes or a list. `reflect.kindOf` gives `.text` for it, and it works as a variant of an untagged union and in a wire layout, where it was a compile error. `wire.Error` gets `LengthMismatch`.

- Requires Zig 0.17.0 (`minimum_zig_version`). The `toml`, `zbor` and `zbench` dependencies and the vendored benchmark baselines are updated to match.
- A BSON datetime read into a field that is no time is `error.UnexpectedType` where the field's type names what it reads (it was `error.UnsupportedBsonType`).
- A field option of a call that names a member of a `Raw`, a `ByteString` or a packed struct (`.fields = .{ .bytes = ... }`) is a compile error; no read or write looked at it.
- A BSON integer field takes a double that holds a whole number at most 2^53 from zero, as JavaScript sends a number beyond 32 bits; it was `error.UnexpectedType`.
- An integer field rejects a float (`1.0`, CBOR `0xf93c00`) in CBOR, MessagePack, YAML and TOML with `error.UnexpectedType`: those formats have a float type of their own. A JSON integer field takes a whole number in any spelling (`1.0`, `1e2`, `12300e-2`), decided on the digits of the text and never on a binary64 value; ZON does the same for a float literal. `2.5` is `error.UnexpectedType`.
- A float field rejects a finite number too large for its type (JSON `1e999`, a CBOR or MessagePack double read into `f32`) with `error.FloatOutOfRange`. It no longer rounds to infinity.
- CBOR, MessagePack and BSON never read a byte field (`[N]u8`, `zerde.ByteString`) from a text string, nor a text field from a byte string (`error.UnexpectedType`).
- CBOR writes a `[N]u8` field as a byte string, as MessagePack, BSON and the binary format do. It was a text string. A string literal (`*const [N:0]u8`) is still written as text.
- The CBOR reader rejects:
  - text that is not UTF-8 (`error.InvalidUtf8`);
  - a map that repeats a key at any depth, with keys compared as RFC 8949 §5.6.1 defines (`error.DuplicateField`);
  - a tag other than 55799 around a typed value (`error.UnexpectedTag`);
  - more than 128 open containers (`error.CborNestingTooDeep`);
  - a length that claims more items than the input has bytes.
- The JSON reader rejects text that is not UTF-8 (`error.InvalidUtf8`).
- JSON, MessagePack and BSON reads reject an object that repeats a key at any depth, typed or untyped (`error.DuplicateField`), as CBOR, TOML, YAML and ZON already did. JSON compares decoded names.
- MessagePack and BSON reads reject more than 128 open containers in a skipped value (`error.MsgpackNestingTooDeep`, `error.BsonNestingTooDeep`).
- A BSON read walks a skipped sub-document and sizes every element as the BSON specification defines. It previously jumped over the declared length. Malformed documents give `error.InvalidDocumentTerminator` or `error.InvalidDocumentLength`. An undefined type byte gives `error.UnsupportedBsonType`.
- A dynamic `Value` rejects a JSON number that is not a finite double (`error.FloatOutOfRange`; it was infinity). A `Value` read from CBOR holds a byte string as bytes; it was text.
- The JSON writer writes a float as the shortest digits that read back to the same value, laid out as ECMAScript `Number::toString` (RFC 8785): `1e+21`, `5e-324`. Values from 1e-6 up to 1e21 are unchanged.
- The JSON writer rejects NaN and infinity (`error.NonFiniteFloat`). The JSON string writer, the CBOR text writer and the JSON `.string` byte encoding reject text that is not UTF-8 (`error.InvalidUtf8`).
- `sliceDeserializer` and `readerDeserializer` of CBOR, JSON, MessagePack and BSON allocate while reading. A caller that uses one directly must call `deinit`, also for borrowed input. `parseSlice*`, `deserialize*` and `value.parse*` already do.
- `cbor.CborSerializer` takes a second comptime parameter after `Config`: `deterministic`. `cbor.serializer` builds the type from the write config.
- A field `rename` that is not valid UTF-8 is a compile error.
- A `Raw` field's `validate` under a wire read (`wire.decode`, `wire.Resumable`, `wire.StreamResumable`) needs the new field option `validate_bytes`, the most bytes the validator allocates for one item, and is a compile error without it; use `0` for a validator that allocates nothing. A typed read is unchanged unless it states `validate_bytes`.
- A struct with a `check` that holds a text or byte string is a compile error under `wire.StreamResumable` itself, and under its sizes: the string stays in the stream and the check read output bytes at its stream offset (or got `error.OffsetOutOfRange`) instead of the text. A `Raw` and a sorted map's key are copied into the output and keep working.
- `wire.encode` takes the read config of a decode of the same type as a new last comptime parameter, `read_cfg`, and holds its rebuild to that read's limits (`error.LengthOutOfBounds`, `error.TooManyItems`, the format's nesting error). Every list that is not a list of scalars needs a bound for it (a field's `max_len`, or `max_items` in `read_cfg`): a compile error otherwise. `wire.fromWire` takes a new second parameter, `limited`: `null` for no read limits, or `wire.Limited(Format, serde_cfg, read_cfg)`.
- `json.JsonSerializer` takes a second comptime parameter after `Config`: `mode` (`.plain`, `.canonical`, `.canonical_buffered`), as `cbor.CborSerializer` has `deterministic`. `json.serializer` builds the type from the write config.
- `meta.FieldOrder` has a new value, `.utf16`, so a `switch` over every value of it no longer compiles until it handles it.
- `reflect.Kind` has a new value, `.@"packed"`, so a `switch` over every value of it no longer compiles until it handles it.
- `Diagnostic.pushField`, `pushIndex` and `pop` are removed. A path longer than 64 segments now keeps its innermost segments and prints `root[...]` before them.
- An untagged union with a non-exhaustive enum in name form and an integer variant does not compile: the enum takes integers too, since a value without a name is written as its number.
- `enum_repr = .integer` refuses a name in MessagePack and ZON (`error.UnexpectedType`), as in the other formats.
- A value read from a default is allocated like one read from the input, so a read of a struct with a string, slice or pointer default needs `zerde.free` (or an arena) also when the input does not name the field. `zerdeFree` is called for a default too.
- MessagePack refuses an array or map whose head states more items than the input has bytes for (`error.UnexpectedEndOfInput`), and the binary format lists of items that take no input (`struct {}`, a pointer to one) once their memory, an item counted as one byte at least, passes `max_input_bytes` in one read (`error.LengthOutOfBounds`).
- `resumable.Render` refuses a stored simple value that JSON does not have (`undefined`, `f0`, `f8ff`) with `error.UnexpectedToken`. It wrote it as a number.
- ZON refuses more than 128 open containers (`error.ZonNestingTooDeep`), more than 128 tokens of Zig that are not ZON (`error.ParseZon`), a number literal of more than 16,384 bytes (`error.InvalidNumber`), text and unknown field names that are not UTF-8, read or written (`error.InvalidUtf8`; a `[N]u8` and a `ByteString` keep any byte), and, in a dynamic value, a number too large for an `f64` (`error.FloatOutOfRange`).
- An option that did nothing is a compile error: a name that is no option of `serde`, of a field or of the format, `serde.fields` of a name that is no field, `optional` on a field that is not optional, `min` or `max` on anything but an integer, a length bound on an integer, and `elem` on a value without elements.
- A read of a type that failed at run time or deep inside the library is a compile error that names the type: a tuple, a function, a slice with a sentinel or an alignment of its own, a struct with a `comptime` field, and a `std.ArrayList` (read a slice; its capacity would come from the input).
- The binary format refuses more than 128 open arrays and pointers together (`error.BinaryNestingTooDeep`), and a varint with a bit above 64 (`error.IntegerOverflow`), which it dropped.
- MessagePack and BSON make a field name that is not UTF-8 a compile error.
- MessagePack compares the string and number keys of a skipped map by value, so a repeat in another spelling (`1` and `cc 01`) is `error.DuplicateField`. The byte `c1` is `error.UnexpectedToken`; it was `error.UnsupportedExtensionType`.
- BSON refuses a skipped boolean byte above 1 (`error.InvalidBooleanValue`) and a binary of subtype 2 whose inner length is not the outer length minus 4 (`error.InvalidBinaryLength`), and reads only the data after that inner length. A field name that holds a NUL byte is a compile error. A member of a type zerde does not map is skipped, so under `deny_unknown_fields` it is `error.UnknownField` where it was `error.UnsupportedBsonType`.
- The binary format, MessagePack and BSON refuse text that is not UTF-8 (`error.InvalidUtf8`), on read and on write: strings, keys, and in a skipped member its strings and keys (and in BSON its regular expressions). `[N]u8` and `ByteString` are bytes and are not checked.
- `wire.fromWire` with `limited = null` refuses more than 128 open containers with `error.WireNestingTooDeep`, a new member of `wire.LimitError`.
- A declared default that holds a text or byte string that is not empty (other than a sorted map's key) is a compile error under `wire.StreamResumable` and its sizes: a span there is a stream position, and a default is not in the stream.
- A sink of the typed walk (`zerde.typed`) declares `fresh(items)`, which gets the new destinations of a read, and its `none`, `unionVoid` and `fromDefault` take the destination to write to and return nothing.
- A slice whose element has size 0 on the wire (`[]const struct {}`, `[]const [0]u8`) is a compile error in `wire.Wire(T)` and everything built on it. The read gave a span that lost the count.
- `zerde.wasm.bytesFromDescriptor` returns `error{NullPointer}![]const u8`, and it and the parse helpers that take a `Slice` refuse a pointer of 0 with a length other than 0 (`error.NullPointer`).
- The `zerde.wasm` serialize helpers return `error.OutOfMemory` when their buffer cannot grow. It was `error.WriteFailed` with some formats.
- A typed CBOR write refuses to open a 129th container (`error.CborNestingTooDeep`). It wrote an item that every read refused.
- The encoder of an encode hook counts the containers around the hook's item in its bound of 128, for its own containers and its `writeRaw` text (`error.JsonNestingTooDeep`, `error.CborNestingTooDeep`).
- A write refuses a `Raw` or extras item that nests past 128 containers with those around it, in the typed writes, the value writers and the hook encoders.
- `PullReader.skip` at the end of a container, where there is no value, is `error.UnexpectedType`, in JSON and CBOR.
- A `json.valueWriter` in the written order (`key_order`) refuses a repeated key (`error.DuplicateField`).
- A deterministic `cbor.valueWriter` or encoder refuses a map with the keys 0.0 and -0.0 (`error.DuplicateField`), and an array or map key that holds a float zero (`error.NonDeterministicEncoding`). `cbor.canonicalize` refuses such a key too.
- `json.canonicalize`, `json.serializeCanonical` and a JSON read of extras report that memory ran out as `error.OutOfMemory`. It was `error.WriteFailed`. So do the JSON and CBOR value writers when a map or array they hold in memory cannot grow.
- A `cbor.valueWriter` without `deterministic` refuses a repeated key (`error.DuplicateField`).
- A JSON write refuses a `Raw` or extras item that closes an array with `}` or an object with `]` (`error.UnexpectedToken`).
- A CBOR write refuses extras with a key that is not definite text with the shortest head (`error.UnexpectedType`, `error.NonDeterministicEncoding`), and, where it merges them among the declared members, extras whose keys do not ascend (`error.NonDeterministicEncoding`) or that name a key twice (`error.DuplicateField`).
- The YAML reader takes a stated subset of YAML 1.2 and refuses the rest, which it read with data dropped or changed: anchors, aliases, tags other than `!!binary`, a collection as a key, directives and a second document (`error.UnsupportedYamlFeature`), a line that nothing takes (`error.InvalidYamlIndentation`), text after a value and a plain scalar that holds `: ` or starts with an indicator (`error.UnexpectedToken`), an empty item of a flow sequence (`error.InvalidYamlFlowSequence`, `[1,]` is `[1]`) and a C0 control character other than a tab or a line break (`error.InvalidYamlCharacter`).
- YAML `yes`, `no`, `on`, `off`, `y` and `n` without quotes are text, which a `bool` field also reads. Booleans are `true` and `false`, capitalized or in capitals too; other spellings such as `tRue` are text. `Null` and `NULL` are null. A plain `# ...` after a value is a comment.
- TOML reads refuse a control character other than a tab in a string or a comment, DEL included (`error.InvalidStringCharacter`), a CR that no LF follows (`error.UnexpectedToken`), and a table defined twice as TOML counts it, through headers and dotted keys (`error.DuplicateField`).
- TOML and YAML reads refuse input that is not UTF-8 (`error.InvalidUtf8`), more than 128 open containers, in YAML and in TOML arrays and inline tables also in a value that no field takes (`error.TomlNestingTooDeep`, `error.YamlNestingTooDeep`), and a number too large for a double in every read, not only into a float field (`error.FloatOutOfRange`).
- The YAML writer quotes more strings and keys (a leading space, indicator, digit, sign or point, a bool word such as `y` or `no`, and `<<`) and escapes every control character (`\xNN`, `\uNNNN` for C1, U+2028, U+2029, U+FEFF). `indent_width` is at least 2, a sequence item pads its `-` to the width, and a struct that writes no field is `{}`.
- TOML and YAML writes refuse an integer outside the range of `i128` (`error.IntegerOverflow`) and more than 128 open containers, which their readers refuse. So does a write of a `zerde.Value` in every format (`error.JsonNestingTooDeep` and the like). Its bytes count as a container in JSON, TOML, YAML and ZON.
- A YAML integer outside the range of `i128` is `error.InvalidNumber` (it was read as text), and a hex float such as `0x1.8` is text (it was read as a number).
- TOML and YAML writes refuse text that is not UTF-8 (`error.InvalidUtf8`), byte arrays and `ByteString` included.
- `yaml.ReadConfig.borrow_strings` is removed. `parseSliceAliased` borrows, and a deserializer borrows when its field `can_borrow_strings` is set.
- A write of a `zerde.Value` uses the encoders of the typed writes. New refusals: an infinity or a NaN in JSON (`error.NonFiniteFloat`), text or a key that is not UTF-8 in any format (`error.InvalidUtf8`), a key with a NUL byte in BSON (`error.InvalidBsonKey`), and an empty key or one with a NUL byte in ZON (`error.InvalidZonKey`). An integer out of range is `error.CborIntegerOutOfRange` and `error.BsonIntegerOutOfRange` where it was `error.IntegerOverflow`. JSON and ZON write a whole float with a point (`2.0`), and a TOML key is bare where TOML allows it.
- `zerde-transcode` prints `error: NAME` and exits with status 1, with no stack trace, and writes nothing to stdout, when it fails. It writes after what a file on stdout holds already, and reads stdin from where it stands.
- The wire integer of a non-exhaustive enum holds every number of its tag type, so `enum(u16) { ok = 1, _ }` is a `u16` in `wire.Wire(T)`, where it was a `u8`. A number without a name trapped there, or became another value in ReleaseFast. A tag type whose width depends on the target, such as `usize` or `c_int`, counts as 64 bits, and one of more than 64 bits is a compile error on the wire.
- A deserializer's `captureExtra` takes no allocator.
- A TOML or YAML list of enums with `enum_repr = .integer` is written as numbers (`[0, 1]`). It was written as names, which a read of the same type refuses.
- `toml.TomlSerializer` is a struct. It was a function of a config type that it did not use.
- A TOML write of a `zerde.Value`, `zerde-transcode --to toml` included, puts a table or a list of tables inline when its path takes more than 128 bytes in a header. A long key over many items gave an output in the square of the value's size. More than 128 open containers are `error.TomlNestingTooDeep`, also when bytes, which are written as an array, are the last of them.

### Added

- `value.serializeWith` takes `deterministic` for CBOR and `indent_width` for YAML.
- `zerde.Uuid`, a UUID in every format: CBOR tag 37 (the bytes without a tag in a deterministic write), the BSON binary subtype 4, a MessagePack bin, the text in JSON, TOML, YAML and ZON, and `[16]u8` in a wire layout.
- The choice `.uuid` of the serde option `bytes`: JSON carries a `[16]u8` as the text of a UUID.
- The serde option `deny_byte_lists`, of a type or a call: a list of integers for a `[N]u8` or a `ByteString` is `error.UnexpectedType`, where a read takes it as the bytes.
- The serde option `deny_null_lists`, of a type or a call: a `null` for a list, a `SortedMap` or a `ByteString` that is not optional is `error.UnexpectedType`, where a read takes it as empty.
- `bson.ObjectId`, `bson.Decimal128`, `bson.Element`, `msgpack.Ext` and `toml.Local`, field types for the items of one format, and `msgpack.writeExt`. `reflect.Kind` gets `.native`.
- `zerde.Timestamp`, an instant in nanoseconds, in every format: CBOR tag 0 (the text without a tag in a deterministic write) and tag 1 on a read, the MessagePack timestamp extension, the BSON datetime, the TOML offset date-time, RFC 3339 text elsewhere, and `wire.Timestamp` in a wire layout. `reflect.Kind` gets `.timestamp`.
#### Canonical JSON (RFC 8785)

- `json.WriteConfig.canonical`, `json.serializeCanonical`, `json.canonicalize` (`canonicalizeWith` takes the read limits), `json.verifyCanonical`, `json.isCanonical`, `value.serializeWith` with `.canonical` and the transcoder flag `--canonical` write, make and check JCS text: no whitespace, strings escaped as the RFC says, keys in UTF-16 order (`serde.field_order` `.utf16`, `meta.utf16Order`), numbers as ECMAScript writes them. A number keeps its exact value or is refused with `error.InexactNumber`: an integer is written only when an `f64` holds it exactly and its canonical text names it, and an `f80` or `f128` only when its text reads back as the same value. `verifyCanonical` allocates nothing and keeps a stack of 128 levels. Non-canonical JSON is `error.NonCanonicalJson`, and an encode-hook key longer than 1024 bytes in a canonical write is `error.KeyTooLong`. A streaming canonical write refuses a `SortedMap` (compile error), `resumable.Render` with `canonical` is a compile error, and a `Raw`, extras object or hook `writeRaw` text must be canonical already; `serializeCanonical` sorts and canonicalizes them. See `docs/`.

#### Field and type options

- `serde.fields.<f>` options `key` (an integer map key, CBOR) and `optional` (`.lenient`, `.nullable`, `.absent`). Nested optional fields (`??T`) distinguish an absent field from `null`.
- Field bounds in `serde.fields`: `min_len`, `max_len`, `min` and `max`. Bounds apply to union variants and are checked before allocation where the length is known. Violations give `error.LengthOutOfBounds` or `error.ValueOutOfRange`. `.elem` bounds each element of an array field. A struct-level `check` runs after a read.
- `serde.field_order` (`.declaration` by default, `.length_first`, `.bytewise`, `.encoded_key`), set per call or per type.
- `serde.declared_in_order` asserts that fields are declared in CBOR encoded-key order. It is a compile error otherwise. A strict read of such a type is a merge walk over fields and keys.
- `serde.extras` (CBOR and JSON): a `cbor.Raw` or `json.Raw` field, or an optional one, collects the unknown text-keyed members as one map. A write merges them back in key order. An entry that repeats a declared member gives `error.DuplicateField`.
- Tagged unions (`union(enum)`) in every format. A variant without a payload is its name. Other variants are a one-entry map of name and payload. TOML writes a union inline, and at the root as a table of one member. ZON writes a variant name as an enum literal. The binary format writes the number of the tag and then the payload. CBOR supports integer variant keys (`.fields = .{ .v = .{ .key = N } }`).
- `serde.enum_repr = .integer`: an enum is written as its number and read only from a number.
- The serde option `int_text = true` of a field or a variant (`.elem` for items and map values), on an integer, a packed struct or an enum in integer form: JSON writes the integer as a string of its digits and reads it from a string or a number. `reflect.FieldInfo` and `VariantInfo` get `int_text`.
- `serde.struct_repr = .array` on a struct: it is written as an array of its fields in declaration order, and read from such an array or from a map with its names (a strict CBOR read takes the array only). It reads what `serde` writes for a tuple struct of two or more fields, `rmp-serde` for a struct, and Go with `toarray` or `as_array`. `reflect.structRepr` says which form a struct has. See `docs/schema.md`, "Structs by position".
- `serde.union_repr = .untagged` on a tagged union (every format but the binary format): the union is written as its payload alone and read by the kind of the next value, with one variant for each kind (a compile error otherwise). A number goes to a variant by its token (`2` is an integer, `2.0` a float; a JSON float variant is written with `.0`), except that an integer token that the integer variant's type cannot hold goes to the float variant; an integer variant read through `usize`, `isize` or a C integer type beside a float variant is a compile error. Whole-input and resumable reads, both writes and `Wire` take it, and a mismatch names the kinds the union takes. See `docs/schema.md`, "Untagged unions". `reflect.unionRepr` and `reflect.variantKinds` describe it.
- `zerde.ByteString`, a variable-length byte string: a CBOR byte string, MessagePack `bin`, BSON binary, or in JSON what the serde option `bytes` says. `[]const u8` stays text.
- The serde option `bytes` (`.string`, `.base64`, `.base64url`, `.list`) selects the JSON form of a byte field. A base64 field that does not decode gives `error.InvalidBytes`.
- `zerde.SortedMap(V)`: a map with text keys, stored as a slice of entries sorted by encoded key. It provides `get`, `getPtr` and `index` by binary search, `max_len` and `.elem` bounds, and the wire layout `{ entries: Span }`. Reads reject a repeated key (`error.DuplicateField`). A strict CBOR read also rejects a key that does not sort after its predecessor (`error.NonDeterministicEncoding`). Other reads (lenient CBOR, JSON) sort the entries. A write rejects entries out of order. Serializers write a map entry's key between `beginMapEntry` and `endMapKey`.
- `zerde.reflect`: comptime reflection of fields, write order, union variants and enums, for generators. The numbers of `enumInfo` and `intRange` are `comptime_int`, so they hold an integer of any width.

#### CBOR and JSON reading and writing

- `cbor.Raw` and `json.Raw`: a field kept as the bytes of one validated item and written back unchanged.
  - A read validates the item with the read's mode and limits at any depth, and rejects an object that repeats a member (`error.DuplicateField`).
  - A write checks each `Raw` and extras item it emits. A deterministic CBOR write rejects an item that is not deterministic.
  - A `Raw` of one format cannot be written in another.
  - `.validate = fn (allocator, bytes) !void` in `serde.fields` runs after the read validates the item.
- CBOR `ReadConfig.mode` (`.lenient` by default, `.strict`). Strict accepts only the deterministic encoding of RFC 8949 §4.2.1 and §4.2.2 (`error.NonDeterministicEncoding`) and rejects tags. An enum written as its number where the type writes its name gives `error.NonDeterministicEncoding`, in the slice and the resumable read. A key that is an array or map holding a float zero gives the same error. The repeated-key check compares neighbours and allocates nothing, also in a `Raw` and in skipped values.
- Read limits `max_depth`, `max_items` and `max_string_len` for CBOR and JSON. `max_depth` is 128 by default and at most 128; a larger value is a compile error. The others are unbounded by default. Violations give `error.TooManyItems` or `error.StringTooLong`.
- CBOR `ReadConfig.refuse_non_finite` (default `false`): NaN and infinity anywhere in the input give `error.NonFiniteFloat`.
- CBOR `ReadConfig.refuse_negative_zero` (default `false`): a float -0 of any width gives `error.NegativeZero`, also in skipped values, keys and a `Raw`.
- CBOR `ReadConfig.allowed_tags` (default `null`, every tag the read accepts by default): a list of the tag numbers that may appear. Any other tag gives `error.UnexpectedTag`, in a skipped value, a skipped key, a union or `SortedMap` key, a `Raw` item, the pull reader or a field. `&.{}` refuses tag 55799 too. The list only narrows: a typed field, a union key and a `SortedMap` key still refuse every tag but 55799 in lenient mode, and a strict read refuses every tag.
- CBOR `ReadConfig.allowed_key_kinds` (default `null`, every kind) and `cbor.MapKeyKind`: a list of the kinds of map key that may appear (`.unsigned`, `.negative`, `.bytes`, `.text`, `.array`, `.map`, `.tagged`, `.simple`, `.float`). A key of another kind gives `error.UnexpectedType`, in a struct, a union, a `SortedMap`, a dynamic `Value`, a skipped value, a `Raw` item, the pull reader and the resumable reads, whatever the schema declares.
- CBOR `ReadConfig.allowed_simple_values` (default `null`, every simple value) and `cbor.SimpleKind`: a list of the simple values that may appear (`.boolean`, `.null_value`, `.undefined_value`, `.unassigned`). Any other gives `error.UnexpectedToken`, in a skipped value, a key, a `Raw` item, a typed `null` or `bool`, the pull reader and the resumable reads. A float is not a simple value.
- CBOR `WriteConfig.normalize_negative_zero` (default `false`): the typed, value, hook and resumable writers write a float zero as +0. A typed or hook write rejects a `Raw` or extras item that holds -0.0. `cbor.canonicalizeWith` and `cbor.canonicalizeIntoWith` take the write options.
- CBOR `WriteConfig.deterministic` (default `false`): the core deterministic encoding of RFC 8949 §4.2.1: definite lengths, keys in bytewise order of their encoding, shortest exact float width, canonical NaN.
- CBOR reads indefinite-length byte and text strings and tag 55799 (self-described CBOR).
- `trusted_text` in the CBOR and JSON read and write configs (default `false`) skips the UTF-8 check of text known to be valid. See `bench/BULK.md`.
- `trusted_text` in the read and write configs of the binary format, MessagePack and BSON does the same.
- `cbor.canonicalize` returns the deterministic form of an item. `cbor.validate` checks an item.
- `cbor.canonicalizeInto(dst, scratch, bytes)` and `cbor.canonicalScratchSize(n)` canonicalize into caller buffers without an allocator. The result is never longer than the input. A map key that is an array or map gives `error.UnexpectedType`.
- `cbor.pullReader` and `json.pullReader`: an event reader (`zerde.Event`) over one item. It provides `skip`, `raw()` (the next item whole) and `readTyped`, and applies the mode, limits and repeated-key check of a typed read.
- `cbor.valueWriter` and `json.valueWriter`: writers for runtime-defined values with `writeEvent`. CBOR lengths are definite. Maps are sorted on close (CBOR deterministic: encoded-key order; JSON: length-first with `key_order = .cbor`). A repeated key gives `error.DuplicateField`.
- `max_container_bytes` for both value writers (unbounded by default) limits the output one open container buffers. A write or close past it gives `error.ContainerTooLarge`, before any allocation.
- Wire-type hooks `zerdeDecode` (over a pull reader), `zerdeEncode` and `zerdeFree` for CBOR and JSON. `zerdeEncode` receives a streaming `Encoder` that enforces its stated lengths, nesting, UTF-8 and, when deterministic, ascending keys. An unfinished hook gives `error.HookIncomplete`. `zerde.free` leaves a type with a hook and no `zerdeFree` alone.
- `Diagnostic.detail` (`zerde.DiagnosticDetail`, `zerde.DiagnosticKind`) gives the expected and found kind, the bounds or range, or the missing, duplicate or unknown field; for JSON and CBOR a value's failure points at the value's first byte.

#### Fixed-layout decoding

- `zerde.wire`: `Wire(T)`, a fixed-layout (C) type generated from a schema type. It uses `Span`, `Opt` and tagged unions as `{ tag, payload }`. A bool is a `u8` checked as 0 or 1. An enum is an 8-, 16-, 32- or 64-bit integer. The module provides `decode`, `encode`, `toWire`, `fromWire`, `describe`, `Hooked(T)` and `HookedWith`.
  - `decode` reads straight into `Wire(T)`, in two buffers of the caller and with no allocator.
  - `fromWire` and `encode` take a `wire.Memory` and reject a span that is outside it, misaligned or overflowing (`Memory.resolve`).
- `wire.encodeArenaSize(Format, T, serde_cfg, read_cfg)` is the size of the arena that `wire.encode` needs for any wire value it accepts, and `wire.Limited` holds a rebuild to a read's limits. The arena of `encode` had no size function, and a wire value the caller built was bound by no limit (a list could be longer than its `max_len`, spans could alias, a span could name its own container).
- `wire.sizes(.{ .whole = Format }, T, ...)` gives compile-time upper bounds, computed in 64 bits, on the two buffers of a `decode`. `decode` rejects an input over `max_input_bytes` (`error.InputTooLarge`).
- `zerde.typed` is exported: the typed walk, generic over a sink. `typed.TypedSink` builds the Zig value and `wire.WireSink` builds the fixed layout.

#### Packed structs

- A `packed struct` is one integer, its backing integer, in every format and in `wire.Wire(T)` (widened to 8, 16, 32 or 64 bits, with its signedness). It was read as a struct of its fields, so a field of the type could not be read and `Wire(T)` did not compile for a type that held one. A read refuses a pattern the type does not define with `error.InvalidValue` (a set `_` bit, an exhaustive enum field that names no tag, the same in a nested packed struct); a number too wide for the backing integer is `error.IntegerOverflow`. `wire.fromWire` refuses with `error.InvalidValue` (`wire.Error`). The type's own `check` runs after the read. Hooks win.
- A packed struct with a `packed union` field, or with a `usize`, `isize`, C integer or enum-of-those field (in it or in a packed struct nested in it), is a compile error, as is a backing integer of more than 64 bits on the wire, a bound on a field that holds one, and a struct-only option (`rename_all`, `fields`, `extras`, `omit_null_fields`, `deny_unknown_fields`, `field_order`, `declared_in_order`, `struct_repr`) in the packed type's `serde`.
- `reflect.kindOf` gives `.@"packed"` and `reflect.backing(T)` its integer type.
- `zig build test` compiles the sources in `tests/compile_fail` and expects each to fail with the error its table in `build.zig` names.

#### Raw validators

- `serde.fields.<f>` option `validate_bytes` (with `validate`): the most bytes a `Raw` validator allocates for one item. Every read runs the validator on a block of that size taken from its allocator and given back after the call, so a validator that needs more fails with `error.OutOfMemory`, also in a typed read. A wire read takes the block from the reader's scratch region (`decode`) or from the end of the output (`Resumable`, `StreamResumable`), and `wire.sizes` counts the largest one.
- `cbor.validateScratch(n)`, `cbor.pullReaderScratch(cfg, n)` and `json.pullReaderScratch(cfg, n)` are the bytes that `cbor.validate`, and a validator that reads an item of at most `n` bytes with `cbor.pullReader` or `json.pullReader`, take. They use the list-growth rule of the arena bounds (`sizing.growth`), as `.raw` fields do. `cbor.itemScratch` and `json.itemScratch` are the terms of a lenient CBOR and a JSON `Raw` that the size functions use.

#### Chunked and windowed I/O

- `zerde.resumable.Decoder(T, serde_cfg, cbor_cfg)` (`Reading(Sink, ...)` for another layout) reads strict CBOR that arrives in chunks (`feed`, `finish`). For every way the input is cut, it returns the value or error of the whole-input strict read. A struct must set `deny_unknown_fields`, unless it is a struct by position. Nothing is freed on an error, so the allocator must be an arena or a fixed buffer. `bulk.Utf8Stream` and `cbor.verifyStrict` support it.
- `wire.Resumable(T, serde_cfg, cbor_cfg)` runs the resumable decode into `wire.Wire(T)` in a caller region. Its bounds are `wire.sizes(.resumable, ...)`.
- `wire.StreamResumable(T, serde_cfg, cbor_cfg)` runs the resumable decode but leaves text and byte strings in the stream; a span is a stream position. Its bounds are `wire.sizes(.stream, ...)`.
- `zerde.resumable.Writer(Format, T, serde_cfg, format_cfg)` writes a typed value as JSON or CBOR in fixed windows with a caller-owned cursor (`fill(value, window)`). The bytes equal those of `serializeWith`. `min_window` is the smallest window that always makes progress. Extras, encode hooks and the sequence fast path are compile errors in a resumable write.
- `zerde.resumable.Render(json_cfg)` renders stored strict CBOR as JSON in windows (`fill(stored, window)`). The output equals that of the strict pull reader into `json.valueWriter`. The first window checks the whole item, so nothing is written for an item that cannot be rendered.
- `zerde.gather` (`encode`, `assemble`, `Ref`) writes a CBOR frame as a skeleton plus references to the byte strings and `Raw` items of at least `min_len` bytes that it leaves out. It uses caller regions and no allocator. `typed.serializeInto` takes a serializer the caller made.
- `zerde.bulk`: word- and vector-at-a-time scans for the end of a JSON string, escaping by runs, and UTF-8 validation. The JSON and CBOR backends use them. Run `zig build bench-bulk` to benchmark them.
- Read limit `max_items` for TOML and YAML, counted as in CBOR and JSON (`error.TooManyItems`). It is unbounded by default.
- TOML reads take the whole of TOML 1.1. New are the dates and times, inline tables, over several lines too, literal strings and keys (`'...'`), multi-line strings (`"""` and `'''`), the escapes `\e` and `\xHH`, a byte order mark, and a dotted key into a table that only a longer header made. `error.UnsupportedTomlFeature` is gone.
- TOML writes use inline tables where TOML has no other form: a typed list of lists of structs, and in a `zerde.Value` an object beside other values in an array or below another array.
- `zerde-transcode --max-output BYTES` refuses a longer output (`error: OutputTooLarge`).

### Changed

- CBOR under `deny_unknown_fields` without `extras` rejects an undeclared struct key as it is read (`error.UnknownField`), without checking or recording it.
- JSON no longer converts a number it skips, so a skipped field accepts a number too large for any type.
- TOML and YAML parse failures report the failing input offset in `Diagnostic`.
- YAML writes an empty array as `[]` and reads an empty document as an empty struct.
- JSON struct field names, union keys, bare variant names and enum names are matched where they are read, in a stack buffer as long as the longest declared name, without allocation. ZON reads an enum name the same way.
- A rewritten string (a JSON string with an escape, a chunked CBOR string, bytes decoded from base64) is measured first and written once into an allocation of exactly its length. A skipped chunked CBOR string is checked and not buffered.
- CBOR and JSON write struct field names and enum names as bytes made at compile time and check them as UTF-8 then, not on every write.
- The JSON reader checks a string as UTF-8 only when the scan for its end saw a byte of 0x80 or above, so ASCII text takes one pass.
- The CBOR reader decides strict mode and the `max_items` count at compile time. A read config that names neither `mode` nor `max_items` carries no per-head check.

### Fixed

- `wire.sizes`, `wire.encodeArenaSize`, `wire.Resumable`, `wire.StreamResumable` and `resumable.Writer` compile for a type that recurses through more than one member, or holds another type twice at many levels; they exceeded the compiler's branch quota. A size charges strings, declared defaults and the literals of a `check`'s rebuild for no more than `max_items` allows, and the strings of a resumable or stream read for no more than its `max_input_bytes`, the default included. So a type whose lists recurse with a `max_len`, which multiplies past any integer, has a size, and other sizes are smaller where the fields' bounds multiply to more than the items allow. A product that neither limit bounds is a compile error.
- `wire.decode` of a `[N]u8` needs no room in `output` for a base64 text, an escaped JSON string or a chunked CBOR string. `wire.sizes` did not count that room, so a long array was `error.OutOfMemory` in buffers of the stated size. A typed read of such an array allocates nothing either.
- A TOML write of a field of the type `[0]T` with a struct `T` writes `[]`; it gave `error.EmptyTomlArrayOfTables`.
- `?cbor.Raw` reads a tagged item; it was `error.UnexpectedTag`.
- A resumable write of an integer of more than 64 digits, such as a `u256`, failed near the end of a window with `error.WriteFailed`. `Writer.min_window` holds the widest integer of the schema.
- A field of a type wider than `i128` takes `min` and `max` bounds of any value; one beyond `i128` was a compile error.
- An enum with a tag wider than `i128` could not be read back from a number above the largest `i128` (`error.IntegerOverflow`).
- TOML reads the whole TOML 1.0 number grammar (`1_000.5`, `inf`, `nan`, `0xDEAD_BEEF`); the library's own TOML writer wrote `inf` and `nan`, which the reader refused. A TOML or YAML float is written with a point or an exponent (`2.0`, `1e+39`) and reads back as a float; it was written as `2` (an integer in both formats) or as the digits of `1e39`. `zerde.Value` writes TOML and YAML floats the same way.
- YAML reads `.inf` and `.nan` as floats, and a hex integer with an `e` or `E` digit (`0x1E`) as an integer. A string such as `.nan` or `0x1E` is written quoted.
- A float field refuses a number too large for a double in YAML, TOML and ZON (`1e999`: `error.FloatOutOfRange`), as JSON does; they read infinity.
- A YAML read takes the same small stack at any depth. A read of 128 nested block mappings took some 480 KiB in a release build.
- MessagePack writes a signed integer from 2^63 to 2^64-1 (an `i128` field), which was `error.IntegerOverflow`.
- A ZON integer field takes a whole float literal (`2.0`, `1e2`, `0x1p4`) exactly from its text; `1e100` for an `i64` is `error.IntegerOverflow` where it was a panic.
- A JSON integer field takes `1.0`, `1e2` and `12300e-2` by the digits of the text, for any integer width (a `u256` takes `1e50`). An enum's number tag follows it; a number beyond the range of `i128`, or of the tag type where that reaches further, is `error.IntegerOverflow`.
- JSON: `-0` read into an unsigned integer is 0. It was `error.IntegerOverflow`.
- A fixed-length array of elements that own memory (`[2][]const u8`) leaked the elements already read when a later one failed. A slice whose allocation failed leaked the same way.
- `parseSliceAliasedWith` ignored every read option except `max_input_bytes`.
- Named `ReadConfig` values (`json.ReadConfig{ .borrow_strings = true }`) compile. Only anonymous literals did.
- BSON: a dynamic `Value` can be read from a document. The root had no kind.
- The ZON reader freed memory twice when a document had compile errors.
- The rebuild walks that the sizes use (`check` and `encode`) count a sorted map as one container, as a read does, and apply the `elem` bound of the field that holds it to each entry's value. A struct with a `check` below a sorted map, at `max_depth`, was missed.
- Under a wire decode a `Raw` validator ran with the output region as its allocator, which no size counted: the documented validator (a pull reader is some 8 KB) failed on the first item with `error.OutOfMemory`. It now runs on a block of `validate_bytes` from the scratch region, or from the end of the output in a resumable read. `json.Raw` decoded an escaped string or member name into the output as it checked it; it now uses the reader's memory, as `cbor.Raw` does, and the JSON scratch size counts those strings.
- The arena bound of a list that draws on the shared `max_items` budget (`wire.sizes`, `encodeArenaSize`) ignored the element size of the lists nested below it, so a larger nested list could exceed the bound; it also dropped the largest `validate_bytes` below such a list. Both are counted now.
- The documented bound of a wire decode (`wire.sizes`) was not enough for a type with a struct `check`. The check runs on a typed copy that the sink rebuilds in the output region once the read has filled it, and no size counted that rebuild (a list of non-scalar elements can take twice its wire size). Each size now adds the largest rebuild over the structs with a `check`, so a region of the documented size is enough; the sizes grow for such a type. A stream read checked the wrong bytes of a text that stays in the stream; see Breaking.
- CBOR: a lenient read takes a map key through tag 55799 (self-described CBOR) in a struct, as a union read does, and in a skipped map, a `Raw` item and the pull reader. 55799 inside a key (in an array or under another tag) is ignored when keys are compared; the bytes of a `Raw` item are not changed. A struct key behind the tag matched no field, so `a1 d9d9f7 6161 05` left field `a` unset; an unknown key behind it was refused as extras; and a key with the tag did not repeat the same key without it; a pull reader gave no `error.DuplicateField` for the pair.
- A field the input does not name took its default from static memory, which `zerde.free` and a failing read then freed. A default is now a copy.
- A read that failed at the end of the input (`error.TrailingCharacters`) leaked the value, through every entry point and `zerde.value`. A dynamic `Value` leaked an array item that the list could not hold, and `deserialize` from a reader leaked the input of a TOML or YAML document that does not parse.
- `parseSliceAliased` of a TOML or YAML document returned strings and map keys with escapes that pointed into the freed document. They are copied into the caller's allocator.
- An aliased read handed a `[]u8` field the input's own bytes, which the caller may not write to. It is a copy.
- `[N:s]T` fields read without their sentinel.
- A present optional was marked present through an undefined value, which crashed in ReleaseSafe and on 32-bit targets.
- A value of a non-exhaustive enum that has no name crashed the text and tree formats. It is written as its number and reads back, in a strict CBOR read too.
- A few bytes that state a long list made a CBOR, MessagePack, binary or resumable read allocate for the whole of it at once (5 bytes asked for 34 GB). The memory now follows the input: a list of at most 64 KiB, or of items about as large as their bytes, is one exact allocation, and any other grows as its items arrive.
- `resumable.Decoder` and `resumable.Writer` measured a union's Zig variant names, not its names on the wire. With `rename` or `rename_all` a longer name overflowed the decoder's key buffer, and a write with a window of `min_window` bytes made no progress.
- A `cbor.ReadConfig` value (not only an anonymous literal) compiles as the config of a resumable read.
- A ZON document of 40 KB of `.{` or `!` overflowed the stack of Zig's parser.
- A recursive type read from the binary format overflowed the stack on about 100 KB of input.
- The binary format wrote `minInt(i64)` and could not read it.
- A few bytes that state a long list of pointers to `struct {}` made a binary format read take all memory.
- BSON wrote an `f80` or `f128` through `f64`: digits were lost, and a large value became infinity.
- On a 32-bit target, the binary format could not write or read an integer above 32 bits.
- MessagePack could not skip an unknown member that holds an extension value, a timestamp for one.
- BSON refused an unknown top-level member of a type it does not map, such as the `_id` ObjectId of a MongoDB document or a datetime.
- A binary of subtype 2 read as its inner length followed by the data.
- A wire decode pointed the span of a default text or list at static memory, outside the input and the arena (`error.OffsetOutOfRange` natively, a span into the module's data on wasm32). The default is copied into the output, and the region sizes count it.
- A wire decode left bytes the arena held before in the padding and unused union bytes of the items its spans name.
- `wire.fromWire` with no limits recursed until the stack overflowed on a span that names its own container.
- A `zerde.wasm` parse of a descriptor with a null pointer cast it, with a length of 0 and with any other.
- `PullReader.skip` at the end of a container panicked in Debug and lost its place in ReleaseFast.
- A `json.Raw` of 129 nested containers was written, and then no read took it.
- `cbor.canonicalizeInto` panicked on a scratch region too small to align.
- A CBOR write of `std.math.minInt(i128)` panicked. It is `error.CborIntegerOutOfRange`.
- A plain JSON write took a `Raw` such as `[1}`, and a CBOR write extras that wrote a declared member twice, which no read took.
- A short invalid TOML document (`a = [["b"]`) and a YAML mapping that repeats an escaped key freed memory twice, and both readers leaked on other failures. The document of a read has one owner for its memory.
- Deeply nested TOML and YAML input overflowed the stack, and a document of many keys took quadratic time.
- The YAML reader dropped every line after an indentless sequence, and read a comment, a tab after `:` or a byte order mark as part of a value or a key. A TOML tab inside a string was refused.
- The YAML writer misaligned the fields of a sequence item whose first field is a struct, wrote a struct without fields as null, wrote strings with control characters or a leading indicator that did not read back, put a `ByteString` value on the line below its key, and refused a root list of strings (`error.InvalidYamlState`).
- A TOML or YAML read into `f80` or `f128` went through a double and changed the value. A repeated YAML key was reported at a later line. A TOML header with a space after `[` was refused.
- The TOML writer wrote DEL raw, wrote an optional list of structs and a `ByteString` as tables that did not read back, and did not escape an enum name.
- A TOML write of a `zerde.Value` left out a null and an array that holds an object among other items, without an error. A null is `error.TomlNullUnsupported`, and such an array has inline tables.
- A `zerde.Value` write did not compile for a 32-bit target, and one in BSON not for wasm32-freestanding.
- A CBOR write of the least `i128` in a `zerde.Value` overflowed.
- A TOML, YAML or ZON number with `_` in it could give a wrong float, and some 80 bytes of such a number stopped a safe build or kept an unsafe one busy without end. A typed YAML write of a string with that text did the same.
- A TOML or YAML read into an `f16` or `f32` rounded the number twice. An `f16` read from JSON rounded a tie up. An `f80` read from JSON, TOML or YAML could be off by one in its last bit, for a number of 20 digits. Each float is the nearest one of its type.
- A short number such as `1e-4900` took milliseconds to read as an `f80` or an `f128`, in JSON, TOML and YAML in a field of such a type and in ZON anywhere in the document. It takes microseconds.
- ZON field names chosen to collide in the hash table of Zig's `ZonGen` made a read quadratic, and a document of invalid words built a list of errors some 88 times its size. The reader checks Zig's syntax tree itself and stops at the first error. A document with more than one error can report another one's location.
- A ZON number is rounded once, in the type of its field, and a hex number of more digits than an `f128` holds is no longer rounded from too few bits.
- A lenient CBOR read of maps nested as map keys copied the innermost key some 16,000 times, and `cbor.canonicalizeInto` walked the chunks of a key again in every comparison. An input with two faults can report the other one: a repeat inside such a key is found once the outermost key is complete, and `canonicalizeInto` can report `error.NoSpaceLeft` before a repeated key in chunks.
- A JSON or CBOR read of a type with extras inside a decode hook that passes an allocator of its own (`reader.readTyped`) freed memory with the wrong allocator.
- `resumable.Decoder` wrote a `[N]u8` to its old address when it was moved between two chunks, and allocated the whole length that the head of a string states before any byte of it arrived.
- A canonical JSON or deterministic CBOR write let an extras entry stand in for a declared optional member that was left out. It is `error.DuplicateField`, as in the other writes.
- A streaming canonical JSON write (`zerdeEncode`) accepted a repeated empty key.
- The `check` of a type read by `wire.decode` saw an undefined sentinel in a `[N:s]T` whose element is not `u8`.
- `Diagnostic.format` trapped on an integer out of the range of a signed type wider than 128 bits. For an unsigned type of 128 bits or more it said that a number too large must be at least 0. Both say `value is out of range`.
- The tree of a TOML or YAML document takes some 80 times the text at most, where it took some 140 times. An arena can keep some 150 times.

## 0.1.0

First public release of `zerde`.

- added a comptime-specialized typed serialization layer for Zig structs, enums, arrays, slices, optionals, and scalar values
- added format backends for binary, BSON, CBOR, JSON, MessagePack, TOML, and YAML behind one shared typed API
- added owned, arena-backed, and aliased slice parse entrypoints, plus recursive cleanup helpers for owned decode paths
- added wasm/WASI helpers for pointer+length interop and format-aware parsing and serialization inside wasm modules
- added structured parse diagnostics with field-path and input-location reporting
- added corpus-driven roundtrip tests across all supported formats
- added per-format benchmark suites and benchmark history, including comparisons against standard-library or ecosystem baselines where available
- added CI, benchmark, and tag-based release workflows for GitHub Actions
