# Formats

What each format writes, what its reader accepts and refuses, and the limits a read takes. How a type is described is in [schema.md](schema.md).

## Format options

Pass the options of a format as the last argument:

- CBOR `WriteConfig.deterministic` writes the core deterministic encoding of RFC 8949 §4.2.1: definite-length maps, fields in the bytewise order of their encoded keys, and the shortest exact float width. The field order is `field_order` `.encoded_key`, which gives the §4.2.1 order for any mix of text and integer keys. Equal values produce equal bytes, so the output can be hashed or signed. A deterministic write with another `field_order` is a compile error. The default write uses indefinite-length maps in declaration order. `serialize` is this default write, not the deterministic one; pass `.{ .deterministic = true }` to `serializeWith` for bytes that can be hashed or signed.
- JSON `WriteConfig.bytes` and `ReadConfig.bytes` choose how a `[N]u8` field is carried: `.string` (the default; raw bytes in a string), `.base64` (padded, RFC 4648 §4) or `.base64url` (unpadded, RFC 4648 §5). Reader and writer must agree.

```zig
// The same value always encodes to the same bytes.
try zerde.serializeWith(zerde.cbor, &out.writer, spec, .{}, zerde.cbor.WriteConfig{ .deterministic = true });

// A digest as base64 in JSON.
try zerde.serializeWith(zerde.json, &out.writer, record, .{}, .{ .bytes = .base64 });
```

## What the CBOR and JSON readers accept

Both readers accept the well-formed forms of their format that a typed value can hold, whatever encoding the encoder chose. For CBOR (RFC 8949 §5.3) these are non-minimal heads, any float width, unsorted maps, and indefinite-length arrays, maps and strings. Reading does not change what a value writes as, so output stays deterministic. The readers do **not** accept every well-formed input. They refuse:

- text that is not UTF-8; a byte string for a text field or the reverse; a chunk of an indefinite string of the wrong type (CBOR). In JSON this includes a lone surrogate escape such as `"\udc00"`. It is grammatical (RFC 8259 §8.2) but has no UTF-8 form (`error.InvalidUnicodeSurrogate`).
- a float for an integer field in CBOR, MessagePack, BSON, YAML and TOML, even `1.0` (`error.UnexpectedType`): those formats have a float type of their own, and a float is not an integer in them. JSON has one number type, so whether a number is written `2` or `2.0` is the writer's choice, and a JSON integer field takes a whole number in any spelling: `2.0`, `1e2`, `12300e-2` and `-0.0` read as 2, 100, 123 and 0. The value is worked out from the digits and the exponent of the text and never from a binary64 value, so `100000000000000000000.0`, `9007199254740993.0` and `1e50` for a `u256` are exact, and `1.0000000000000001` is not 1. `1.5` and `1e-1` are `error.UnexpectedType`, and `256.0` for a `u8` is `error.IntegerOverflow`. `-0` is the number zero, so a `u8` field accepts it, as it accepts `-0.0`. An enum's number tag is read the same way (`1.0` reads the enum; a tag beyond 128 bits is `error.IntegerOverflow`). ZON takes a whole float literal for an integer field the same way, decided exactly from the literal's text (`2.0`, `1e2`, `1_000.0`, a hex float such as `0x1p4`); `1e100` for an `i64` is `error.IntegerOverflow`. A number too large for its float field is `error.FloatOutOfRange` in every format (`1e999`, not infinity).
- more than 128 open containers (`error.CborNestingTooDeep`, `error.JsonNestingTooDeep`), so a hostile input cannot exhaust the stack; and a CBOR length that claims more items than the input has bytes
- a CBOR map with two equal keys (`error.DuplicateField`). The check covers every map, including those in skipped values. Keys are equal as RFC 8949 §5.6.1 defines: `1` and `1.0` are different keys, `0.0` and `-0.0` are the same, and NaNs are the same when their significands match. Arrays, maps and tagged keys compare by value, so two spellings of one key are one key.
- a CBOR tag around a value that a typed field reads (`error.UnexpectedTag`), except 55799 (self-described CBOR) and, around the byte string of a byte field in a lenient read, 64. A skipped value may carry any tag, unless `allowed_tags` restricts tags.
- an object or map that names a key twice, in every format and every read (typed or `zerde.value`), at any depth, including skipped values. The error is `error.DuplicateField`, except for ZON, which reports `error.ParseZon`. A JSON name is compared as decoded text (`a` and `\u0061` are one name). A MessagePack string or number key is compared by its value, so `1` and `cc 01` are one key, and the integer `1` and the float `1.0` are two. An array, map or extension key is compared by its encoded bytes, so two spellings of one are two keys. RFC 8259 §4 leaves repeated names to the reader; zerde refuses them, as `std.json` does by default. A struct that denies unknown members without extras refuses the object at its first undeclared key (`error.UnknownField`), so a repeat of that key is never reached.
- in a dynamic `Value`: a JSON integer outside the range of `i128` (`error.InvalidNumber`); a float literal too large for a double (`error.FloatOutOfRange`); a CBOR map key that is not text (`error.UnexpectedType`); a tag (`error.UnexpectedTag`); and a simple value other than false, true and null (`error.UnexpectedToken`). A struct reads text and integer keys and skips a key of another type with its value.

A JSON read skips one byte order mark before the text, as RFC 8259 section 8.1 allows, and offsets in diagnostics count its three bytes. `json.canonicalize` takes such a text and `json.verifyCanonical` refuses it (`error.NonCanonicalJson`).

### Numbers in TOML and YAML

- TOML reads the whole TOML 1.0 number grammar: `_` between digits in integers, fractions and exponents (`1_000`, `1_000.5`, `1e1_0`), `inf`, `nan` and their signed forms, and `0x`, `0o` and `0b` integers. A leading zero in a decimal integer part (`0123`, `00.5`), `1.`, `.5`, `0X1`, a sign on a prefixed integer and an underscore anywhere but between two digits are refused. An integer outside the range of `i128` is `error.InvalidNumber`.
- YAML reads `.inf`, `+.inf`, `-.inf` and `.nan` (with the `Inf`, `INF`, `NaN` and `NAN` spellings of the YAML 1.2 core schema) as floats. An integer may hold `_` between digits (`1_000`) and may be written in hex, octal or binary (`0b11`), where the YAML 1.2 core schema takes `1_000` and `0b11` for text. A hex integer such as `0x1E` is an integer, though its digits include `e` and `E`; a hex float such as `0x1.8` is text. An integer outside the range of `i128` is `error.InvalidNumber`.
- A float too large for its float field is `error.FloatOutOfRange` in YAML, TOML and ZON, as in JSON, CBOR and MessagePack: it is never infinity. An `inf` literal is a value. In YAML and TOML a number too large for a double is `error.FloatOutOfRange` in every read that takes it, a dynamic `Value` and an integer field included; only a float field wider than `f64` reads it, since it reads a number from its text.
- TOML, YAML and `zerde.Value` write a float with a point or an exponent (`2.0`, `1e+39`; `-0.0`), so that it reads back as a float where the format has a separate integer. Infinity and NaN are `inf`, `-inf`, `nan` in TOML and `.inf`, `-.inf`, `.nan` in YAML.

## What the binary format, MessagePack and BSON readers accept

Each refuses more than 128 open containers (`error.BinaryNestingTooDeep`, `error.MsgpackNestingTooDeep`, `error.BsonNestingTooDeep`), so a hostile input cannot exhaust the stack. In the binary format a pointer counts as a container, since a recursive type would otherwise let the input choose the depth. The typed writers of the binary format and MessagePack do not count the levels, so they write a deeper value, which a read refuses.

A binary format item that takes no input (`struct {}`, or a pointer to one) costs the input nothing, so all lists of them in one read share `max_input_bytes`, an item counted with its memory and as one byte at least (`error.LengthOutOfBounds`).

The binary format writes an integer as a varint of at most 64 bits. A varint with a bit above 64 is `error.IntegerOverflow`. A longer spelling of a value (`80 80 00` for 0) is read, so these bytes are not a canonical form: do not compare or sign them as one.

The three refuse text that is not UTF-8 (`error.InvalidUtf8`), on read and on write. A read checks every string and key, those of skipped members too; an extension value and a byte string are not text. `trusted_text = true` in the `ReadConfig` or the `WriteConfig` of the format skips the check, for bytes that have been checked already: bytes that are not UTF-8 then pass as text.

A struct skips a MessagePack member whose key is no text, such as an integer or a byte string, as it skips a name that no field declares; with `deny_unknown_fields` it is `error.UnknownField`. A `zerde.value` read, a sorted map and a union take text keys only.

MessagePack writes an enum as its number, whatever its `enum_repr`, so that stored data stays readable. A read takes a number or a name, and only a number for an enum with `enum_repr = .integer`.

A MessagePack extension value (a timestamp, for one) is skipped when it is in a member that no field declares. A typed or `zerde.value` read of one is `error.UnsupportedExtensionType`.

A BSON typed or `zerde.value` read takes the types double, string, document, array, binary, boolean, null, int32 and int64. A member that no field declares may be of any type the BSON specification defines (an ObjectId or a datetime, for example) and is skipped; a field or `zerde.value` that meets another type gives `error.UnsupportedBsonType`. The keys of an array are not checked.

## What the TOML and YAML readers accept

Both readers take a subset of their format and refuse the rest, so that nothing is read with data dropped or changed. The whole input must be UTF-8 (`error.InvalidUtf8`), and at most 128 containers may be open (`error.TomlNestingTooDeep`, `error.YamlNestingTooDeep`). The TOML parser holds only arrays and inline tables to that bound: the tables of a dotted key or a header count where a read opens them, so a deeper path that no field takes is read past. A repeated key is `error.DuplicateField`.

Both readers build a tree of the whole document before the typed read, whatever the type declares. The tree can take some 80 times the bytes of the text (`[a.a.a]`, where each key is a table). An arena also keeps the lists that the tree outgrew, some 150 times in all. `max_input_bytes` bounds a read from a reader, 16 MiB by default. `max_items` bounds the tree itself, counted as in [CBOR and JSON](#reader-modes-and-limits): every value, and every key, one that makes a table included (`error.TooManyItems`). It is unbounded by default.

TOML:

- the whole of TOML 1.1 except dates and times, which are errors: tables, arrays of tables, inline tables, dotted keys, bare and quoted keys, the four forms of a string, booleans, numbers as above, and arrays. An inline table may span lines and end with a comma. One byte order mark at the start is skipped.
- a control character other than a tab, DEL included, in a string or a comment is `error.InvalidStringCharacter`, and a CR that no LF follows is `error.UnexpectedToken`.
- the table rules of TOML: a header names a table once, and never one that a dotted key made. A dotted key goes through no table that a header named. Nothing adds to an inline table after its brace. Each is `error.DuplicateField`.

YAML, one document:

- block and flow mappings and sequences, a block sequence also at the column of its key; plain, `'single'` and `"double"` quoted scalars, with every escape of YAML 1.2 §5.7; the block scalars `|` and `>` with their indentation and chomping indicators (an indentation indicator counts from the column of the parent node, and from column 0 for the root, where YAML 1.2.2, sections 8.1.1.1 and 9.1, counts from column -1: PyYAML, go-yaml and js-yaml count from 0, so the letter would read their root strings with one space too many on each line); a scalar key behind `? `; comments; one byte order mark; lines that end in LF, CRLF or CR; `---` before the content and `...` after it. A scalar or a flow collection may stand on the line of `---`.
- a scalar or a flow collection goes over more than one line where each further line is indented more than the parent node. A line break inside a plain or quoted scalar is a space, and `n` blank lines are `n` line breaks; a `\` that ends a line in double quotes joins the lines. A plain scalar over several lines is classified as a whole. A block scalar ends in a line break only where the text has one.
- `!!binary` before a scalar gives the bytes that its base64 text stands for (`error.InvalidBytes` when it does not decode; white space is skipped, and the padding has to be there). A byte field and a `zerde.value` read take them, a text field refuses them (`error.UnexpectedType`), and in an untagged union they go to the variant of bytes.
- `null`, `Null`, `NULL`, `~` and nothing are null. `true`, `True`, `TRUE`, `false`, `False` and `FALSE` are booleans. `y`, `yes`, `on`, `n`, `no` and `off`, in any case and without quotes, are text that a `bool` field also reads, as go-yaml v3 does.
- anchors, aliases, every other tag, directives, a second document, a collection as a key and a node that starts with `%`, `@` or a backtick are `error.UnsupportedYamlFeature`, as is a pair inside a flow sequence (`[a: 1]`). An empty key is `error.ExpectedMappingKey`.
- anything after a value but a comment is `error.UnexpectedToken`, as are a plain scalar that holds `: `, on its first line or a later one, and one that starts with `,`, `]`, `}` or `- `. In a flow collection, a `?` or `-` right before `,`, `[`, `]`, `{` or `}` is refused like `? ` and `- `. A line that no mapping or sequence takes is `error.InvalidYamlIndentation`, as are a tab in the indentation, a block sequence or mapping that stands behind `---` or behind a `-`, `?` or `:` with a tab between, and a blank line with more spaces than the first line of a block scalar. A flow collection that does not close, or has a line that is not indented enough, is `error.InvalidYamlFlowSequence` or `error.InvalidYamlFlowMapping`; a quoted scalar that does is `error.InvalidYamlString`. A control character other than a tab, DEL included, is `error.InvalidYamlCharacter`. Of two faults, the first one in the text is reported.

What the writers put out reads back equal, and text that is not UTF-8 is `error.InvalidUtf8`, also in a byte array or a `ByteString`, since a document holds text only:

- the YAML writer quotes a string or key that would read as anything but a string (`"null"`, `"true"`), that starts with a digit, a sign or a point, as every number and date does (`"1_"`, `"2001-01-01"`, `"1.2.3"`), that starts with an indicator or a space, or that is a bool word, which YAML 1.1 parsers take for a bool. It escapes control characters, U+2028, U+2029 and U+FEFF. It writes a struct without written fields as `{}`, at the root too. A read also takes an empty document for a struct without written fields. It indents by `indent_width`, at least 2.
- the TOML writer escapes control characters, DEL included. TOML has no null, so an optional that is null is left out with `omit_null_fields` and is `error.TomlNullUnsupported` otherwise. An empty list of structs is `error.EmptyTomlArrayOfTables`. A list of lists of structs is written with inline tables: `rows = [[{ x = 1 }]]`.
- a write of a `zerde.Value` uses an inline table where TOML has no other form: for an object in an array that also holds other values, and below another array. It also uses one for a table, or a list of tables, whose path takes more than 128 bytes in a header, dots and quotes included. TOML repeats the path for each item of a list, so the output would otherwise grow with the square of the value. At worst it is some 45 times a JSON input and 134 times a CBOR or MessagePack one. (YAML, which indents each line by its depth, can take some 130 and 260 times.) The plain members of a table are written before its tables, so members can change their order.
- both writers refuse an integer outside the range of `i128` (`error.IntegerOverflow`) and more than 128 open containers (`error.TomlNestingTooDeep`, `error.YamlNestingTooDeep`), as the readers do. So does a write of a `zerde.Value` in every format (`error.JsonNestingTooDeep` and the like). Bytes count as a container in the text formats, which write them as an array.

## What the ZON reader accepts

ZON text goes through Zig's own parser, so the reader takes the whole of ZON. The syntax tree must be ZON throughout, in fields that no type declares too (`error.ParseZon`). A number is converted when a field reads it, in the type of the field, so it is rounded once. It refuses:

- more than 128 open containers (`error.ZonNestingTooDeep`), more than 128 tokens that belong to Zig and not to ZON (`error.ParseZon`), a number literal of more than 16,384 bytes (`error.InvalidNumber`), and text that is not UTF-8, also when an escape such as `\xff` makes it so (`error.InvalidUtf8`). A `[N]u8` or a `ByteString` takes such a literal as its bytes, and is written that way. A skipped string is not decoded, so an escape in it is not checked.
- a name that a struct literal repeats (`error.ParseZon`), and, in a dynamic `Value`, a number too large for an `f64` (`error.FloatOutOfRange`)

The reader decides whether a float literal is a whole number from the text of the literal (decimal, `_` allowed, or a hex float such as `0x1p4`), not from a binary128 value, so a literal with more digits than `f128` holds is not rounded.

`.{}` is both the empty array and the empty object. A typed read takes it as the type says. A dynamic `Value` reads it as an empty object, so an empty array does not keep its kind through ZON.

## Raw items

A field of type `cbor.Raw` or `json.Raw` is one item of that format, checked and kept as its own bytes instead of decoded. Each is a `struct { bytes: []const u8 }` that carries its format in its type. The item is a CBOR item, or the text of a JSON value without the whitespace around it. The read checks it as the mode and limits say: a strict read refuses a non-deterministic item inside it, and a lenient read takes any well-formed one (CBOR tags included). A `cbor.Raw` cannot be written as JSON, nor a `json.Raw` as CBOR; this does not compile. A `Raw` is copied, or borrowed from the input in an aliased parse, like a `ByteString`.

A write checks a `Raw` again, whatever made it, and refuses what is not one item of the format: malformed CBOR or JSON, text that is not UTF-8, and nesting beyond 128 (`error.InvalidUtf8`, `error.CborNestingTooDeep`, `error.JsonNestingTooDeep`, `error.TrailingCharacters`, and the parse errors). The 128 count the containers around the `Raw` too, and a typed write does not open a 129th container of its own either, whether the type or an encode hook asks for it. A read with a smaller `max_depth` can still refuse what was written. So can any read when the `Raw` repeats a key: a write that is neither deterministic nor canonical has no memory to look for a repeat, so it puts such a `Raw` out as it is. Check an item of unknown origin first with `cbor.validate`, or with a read of it as a `Raw` field, or with a `json.pullReader` that takes the whole item (`raw()`). A deterministic CBOR write also refuses a `Raw` that is not itself deterministic, with `error.NonDeterministicEncoding` (or `error.UnexpectedTag`). It promises that equal values give equal bytes, and it cannot keep that promise for bytes it must put out as they are. The write has no allocator, so it does not rewrite them. A canonical JSON write is the same: it refuses a `json.Raw` that is not canonical (`error.NonCanonicalJson`), and `json.serializeCanonical` canonicalizes it.

`zerde.cbor.canonicalize(allocator, bytes)` returns the deterministic form of an item: shortest heads, definite lengths, joined strings, the shortest exact float, and maps in key order. A tag, a repeated key, or an array or map key that holds a float zero is an error, so a strict read accepts the result. Pass the `Raw` or extras field of a lenient read through it before a deterministic write. A non-deterministic write puts a well-formed `Raw` back as it is. `zerde.cbor.validate(allocator, bytes)` checks that one item is well-formed with no repeated key. Checks that need no allocation do not look for a repeated key outside a deterministic write.

`zerde.cbor.canonicalizeInto(dst, scratch, bytes)` is the same without an allocator. It writes the deterministic form to the front of `dst` and returns it. The form is never longer than `bytes`, so a `dst` of that length is enough; otherwise the error is `error.NoSpaceLeft`. It puts a map in key order through an index of its entries in `scratch`, 8 bytes an entry. Each entry is then written once, from the input, in order. A key in chunks is joined first in the part of `dst` that the map will fill, so the bytes of `dst` after the result may change too. `zerde.cbor.canonicalScratchSize(n)` is the scratch for `n` map entries open at once (a map's own and those of the maps that hold it; `error.OutOfMemory` when short).

`canonicalizeInto` differs from `canonicalize` in one way, so the two accept different inputs. `canonicalize` takes a map key that is an array or a map. `canonicalizeInto` refuses it with `error.UnexpectedType`, as the pull reader does, because ordering it would need its own canonical form kept, which has no bound. Repeated keys (any spelling, and 0.0 with -0.0) are `error.DuplicateField`.

JSON writes a float as the shortest digits that read back to the same value, laid out as ECMAScript's Number::toString does (RFC 8785). The form is decimal from 1e-6 up to 1e21 (a whole number has no point: `100`), and scientific with a signed exponent otherwise (`1e+21`, `1.2345e-7`). So `JSON.stringify` writes the same bytes. Negative zero is the one difference: it is written `-0` so that it reads back as itself. The float payload of an untagged union is the exception: its whole numbers get `.0` (`2.0`, `-0.0`) so that they read back as floats; see [Untagged unions](schema.md#untagged-unions). No float is longer than 25 bytes (`f64`) or 41 (`f128`).

## Canonical JSON (RFC 8785)

`WriteConfig.canonical` writes the one JSON form of a value that RFC 8785 (JCS) defines, so that a hash or a signature over it is stable. There are three ways in:

- A typed or `zerde.value` write from Zig data: `zerde.json.serializeWith(&writer, value, .{}, .{ .canonical = true })` streams and takes no allocator; `zerde.json.serializeCanonical(allocator, &writer, value, serde_cfg, format_cfg)` has one; `zerde.value.serializeJsonCanonical(allocator, &writer, value)` writes a `Value`; `json.valueWriter` with `.canonical = true` is the writer for a shape known at run time.
- `zerde.json.canonicalize(allocator, bytes)` (and `canonicalizeWith`, which takes the read limits) turns JSON text into its canonical form.
- `zerde.json.verifyCanonical(bytes)` and `isCanonical(bytes)` check that text is canonical already. They allocate nothing and keep a stack of 128 levels, so a host with no heap can run them, such as a Durable Object that only verifies what a Worker canonicalized. They accept exactly what a canonical write and `canonicalize` put out. A text that is not JSON gets the reader's errors, JSON that is not canonical is `error.NonCanonicalJson`, and a repeated key is `error.DuplicateField`.

The rules:

- No whitespace. Strings are written with the escapes `\"`, `\\`, `\b \f \n \r \t` and lowercase `\u00xx` for other bytes below 0x20, and all else as UTF-8; invalid UTF-8 is `error.InvalidUtf8`.
- Keys sort by UTF-16 code unit at every level (`meta` order `utf16`). It differs from byte order only above U+E000: U+1F600 sorts before U+FB33. A canonical write sorts a struct's fields at compile time; a `SortedMap` is stored in length-first order, so only `serializeCanonical` writes one (a compile error otherwise). A repeated key is `error.DuplicateField`.
- Numbers are written as ECMAScript `Number::toString` writes the `f64`: `1e+21`, `1e-7`, `4.5`, and a zero as `0` (a canonical write does not keep the sign of `-0.0`). A number keeps its exact value or is refused with `error.InexactNumber`; no path rounds. A float is exact when `f64` holds it: an `f32` or `f16` always, an `f80` or `f128` only if its text reads back as the same value in that type. An integer is written only when an `f64` holds it exactly and its canonical text names the same integer: up to 2^53 its digits, above it the text of the `f64` (2^54 is `18014398509481984`, 10^21 is `1e+21`), while 2^53 + 1, 2^60 and 10^30 are `error.InexactNumber`. A number in input text (`canonicalize`) is kept when its canonical text has the same decimal value: `1.0`, `1e2`, `0.1` and `295147905179352830000` pass; `9007199254740993`, `1152921504606846976`, `333333333.33333329` and `1e400` are refused. RFC 8785 rounds such input to the nearest `f64` instead, and I-JSON (RFC 7493 §2.2) asks that a message hold no number with more precision than an `f64`. To carry a large integer exactly, send it as a string (`plans/api.md` (a)).
- The float of an untagged union is written with no `.0`, so a canonical `2` reads back as the integer variant.

A write with `.canonical = true` streams, so it refuses what needs memory or is not canonical already: a `Raw` item, an extras object and an encode hook's `writeRaw` text must be canonical (`error.NonCanonicalJson`), and an encode hook's keys must come in strictly rising order (`error.NonCanonicalJson`, `error.DuplicateField`; the encoder keeps the key before, and the keys of all open maps share 1024 bytes, `error.KeyTooLong`). `serializeCanonical` has the allocator to canonicalize them and to sort a `SortedMap` and a hook's keys instead. `resumable.Render` with `canonical` is a compile error: read the CBOR with `cbor.pullReader` into `json.valueWriter` with `.canonical = true`.

## Reader modes and limits

CBOR `ReadConfig.mode` is `.lenient` (the default; everything described above) or `.strict`. A strict read accepts only the deterministic encoding of RFC 8949 §4.2.1 with the preferred floats of §4.2.2, which is what `WriteConfig.deterministic` writes. Use it as the check at a boundary that requires canonical input. It requires shortest heads, definite lengths only, map keys in strictly ascending order of their encoded bytes, floats in the shortest exact width, NaN only as `0xf97e00`, and no tags (self-described CBOR included). Anything else is `error.NonDeterministicEncoding`, `error.DuplicateField` for a repeated key, or `error.UnexpectedTag` for a tag. Strict checks apply to skipped values and keys too. JSON has no mode, but `json.verifyCanonical(bytes)` is the check at a boundary that requires canonical JSON (RFC 8785): it allocates nothing (see [Canonical JSON](#canonical-json-rfc-8785)).

A strict read finds a repeated key as its neighbour and keeps no record and no sort for it. One data item has one deterministic encoding, so equal keys are adjacent in the ascending order and are compared as bytes. The bound of a `Raw` item has no key scratch. One pair of different encodings is one key: 0.0 and -0.0 (RFC 8949 §5.6.1). A map with both is `error.DuplicateField` (checked with two flags per map). A key that is an array or a map and holds a float zero anywhere inside it is `error.NonDeterministicEncoding`. This is the one input that a strict read refuses although it is well-formed and valid, because telling its repeats needs a record. A deterministic write applies the same rule to the `Raw` and extras values it puts out, and to the keys of its value writer and hook encoder.

Both readers take limits, so a hostile input costs a bounded amount: `max_depth` (open containers; at most 128, a larger value is a compile error), `max_items` (data items in the whole input, keys and values each counted, `error.TooManyItems`; the TOML and YAML readers take it too) and `max_string_len` (bytes of one string after decoding, `error.StringTooLong`). `max_input_bytes` sets the input size for a reader; a slice is already in memory and is not measured.

NaN and the infinities are values in CBOR (RFC 8949 §3.3). They are read into float fields and written. JSON has none (RFC 8259 §6), so the JSON writer refuses them (`error.NonFiniteFloat`). A profile that forbids them in CBOR sets `ReadConfig.refuse_non_finite`. Any NaN or infinity, in a field, a skipped value or a key, is then `error.NonFiniteFloat`.

Negative zero is a value distinct from 0.0 in CBOR (RFC 8949 §4.2.2 writes it `0xf98000`, and a strict read takes it), so by default it is read and written as it is. A profile that keeps no negative zero sets two options, both off by default:

- `ReadConfig.refuse_negative_zero` refuses -0.0 in any float width: in a field, a skipped value, a key, a `Raw` item, a `cbor.PullReader` and the resumable reads (`error.NegativeZero`).
- `WriteConfig.normalize_negative_zero` writes any float zero as +0 (`0xf90000` when deterministic), in the typed write, the value writer, the hook encoder and a resumable write, with or without `deterministic`.

A `Raw` or extras item copied as it is cannot be rewritten. A typed or hook write that normalizes therefore refuses one that holds -0.0 with `error.NegativeZero`. `ValueWriter.writeRaw` rewrites it when the writer is deterministic and refuses it otherwise. `cbor.canonicalizeWith(allocator, bytes, cfg)` and `cbor.canonicalizeIntoWith(dst, scratch, bytes, cfg)` (`canonicalize` and `canonicalizeInto` with the write options in `cfg`) write it as +0 and order float keys as written. A lenient read that does not refuse, followed by a write or a canonicalization that normalizes, stores -0 from JSON text and from any CBOR width as the same bytes. A strict read that refuses -0.0 reads those bytes back. JSON text output of -0 is unchanged (`-0`).

A profile that limits the data model sets three more options. Each is a list of what a read accepts, `null` (the default) restricts nothing, and anything not in a list is refused:

- `ReadConfig.allowed_tags: ?[]const u64`: the tag numbers that may appear. Any other tag is `error.UnexpectedTag`. `&.{}` refuses every tag, 55799 included.
- `ReadConfig.allowed_key_kinds: ?[]const cbor.MapKeyKind`: the kinds of map key that may appear, from `.unsigned`, `.negative`, `.bytes`, `.text`, `.array`, `.map`, `.tagged`, `.simple` and `.float`. A key of another kind is `error.UnexpectedType`.
- `ReadConfig.allowed_simple_values: ?[]const cbor.SimpleKind`: the simple values that may appear, from `.boolean`, `.null_value`, `.undefined_value` and `.unassigned` (the values 0-19 and 32-255). A float is not a simple value, and these options never refuse one. Any other simple value is `error.UnexpectedToken`.

```zig
// No tags; integer and text keys; only booleans and null.
const profile: zerde.cbor.ReadConfig = .{
    .allowed_tags = &.{},
    .allowed_key_kinds = &.{ .unsigned, .negative, .text },
    .allowed_simple_values = &.{ .boolean, .null_value },
};
```

The options follow these rules:

- **They only narrow.** Each refuses input that the position accepts by default, and none makes a position accept more. A typed field refuses every tag except 55799, and 64 at a byte field, in lenient mode, so `allowed_tags = &.{1}` admits tag 1 only in a `Raw` item, a skipped value, or a key that is skipped (an unknown key of a struct, a key of a skipped map). A typed field, and a union or `SortedMap` key, still refuse it. A strict read refuses every tag whatever the list says. A lenient read without `allowed_tags` still reads through tag 55799 and drops it.
- **They apply in every position:** a typed field, a skipped value, a map key (of a struct, a union, a `SortedMap`, a dynamic `Value` and a skipped map alike), a `Raw` item, a `cbor.PullReader` and the resumable reads, in both modes.
- **They apply to the input, whatever the schema.** With `allowed_key_kinds = &.{.text}`, an integer key is refused even where it matches a declared integer field.
- **Tag 55799 on a key** is checked as a tag first, so with no tags allowed `d9d9f7 6161` as a key is `error.UnexpectedTag`. Without a tag restriction, a key's kind is the kind of the item after any 55799 tags, so that key is a text key. A key that carries any other tag is `.tagged`.

The options control only which tags, key kinds and simple values may appear. They do not check a tag's content, byte strings as values, text normalization (NFC) or float width, so a profile with such rules, such as DAG-CBOR or dCBOR, is not fully expressible with them. To check a stored item against the profile outside a typed read, read it as `cbor.Raw` with the same config. A rule across fields is the struct's `check` hook.

`trusted_text = true` (a `ReadConfig` field of CBOR and JSON) skips the UTF-8 check of text and keys. Use it for an item that has been checked once already, such as plaintext this library wrote and a store authenticated. Everything else is still checked: escapes, control characters, the mode and the limits. `WriteConfig.trusted_text` skips the check a writer makes of text on the way out (`error.InvalidUtf8`) for typed strings, the value writers and the hook encoders, so a render of text read under a trusted read does not check it twice. With either set, bytes that are not UTF-8 pass as text, so never set one for input that has not been checked: the output of a write that skipped the check may not read back. A `Raw` is still checked in full when it is written. `bench/BULK.md` measures it: the option saves the check, which is small natively, and does not save the escape scan.
