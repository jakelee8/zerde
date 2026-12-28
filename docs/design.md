# Design decisions

Why zerde reads, writes and refuses what it does, for a reader who wants to change it. What each option and format does is in [schema.md](schema.md), [formats.md](formats.md) and [streaming.md](streaming.md).

## Rules for every format

- **A read takes each well-formed spelling of a value when the declared type leaves one meaning for it,** except the [inputs that stay refused](#inputs-that-stay-refused). A write puts out one spelling. A spelling with two meanings is never guessed: the type or the call states which one is meant.
- **A strict CBOR read keeps one encoding for each value,** so it takes none of the other spellings. The resumable reads are strict CBOR.
- **The kind of the next token selects the spelling.** There is no second try, so the usual spelling pays nothing for the others.
- **What a format cannot do is a compile error at the call** where the type shows it, and not a run-time error. Where the value decides, as for a `Value`, a tagged union or an optional at the root of a TOML document, the error comes at run time. [What a format cannot hold](formats.md#what-a-format-cannot-hold) lists the compile errors.
- **What a value means is a serde option, for every format.** The config of a format holds its syntax and its limits. An option that a type states holds for its reads and its writes alike.
- **The rule of a type is read in one place.** An option about lists, maps or bytes that a type states reaches up to the next struct or union, which has its own `serde`. No type around it changes it.

## Decisions and their reasons

| Subject | Decision | Reason |
|---|---|---|
| `null` for a list or map | Read as empty, unless `deny_null_lists` is stated | Go writes null for each nil slice and map |
| Bytes in JSON | No default encoding | Encoders disagree (base64, base64url, a list of numbers), and a wrong guess gives wrong data without an error |
| A list of integers for bytes | Read, unless `deny_byte_lists` is stated | serde writes bytes so by default. In some data models the list is another value |
| `deny_byte_lists` over `bytes = .list` in a JSON read | A compile error | The list is the only form of the field there. Reading it would drop the option, and refusing it would refuse what a write puts out |
| The text of a UUID for a `[16]u8` | A value of `bytes`, for JSON alone | It is one more way to carry bytes, so it has the places and the precedence of the others |
| `zerde.Uuid` | A type beside that choice, and no version check | A tag or a subtype says "UUID", which bytes do not. Every 16 bytes are a UUID to a format |
| A string that is built for a `[N]u8` | Built in the array itself | The type states its length, so it needs no allocation, and a wire read no room for one |
| `bytes` of a call | Fills in for the types that state none | Replacing the choice of a type would make that type's format wrong without an error |
| An integer as text in JSON | The field option `int_text`, and no option of a type or a call as a whole | A JavaScript reader holds every number as a binary64. An option over every integer would turn counts and versions into strings that no reader expects |
| The text of such an integer | Read by the grammar and the conversion of a JSON number, and a number is read too | Each has one meaning in the field. A stricter grammar would be a second rule |
| Times, UUIDs and native items in `Value` | Three variants, `timestamp`, `uuid` and `native` | A time and a UUID have a meaning in every format. An ObjectId has none outside BSON |
| `Timestamp` | One integer of nanoseconds | No value of it is invalid |
| A float wider than 64 bits in CBOR, MessagePack, BSON and the binary format | A compile error in reads and in writes | No `f64` keeps every value, so no write can take the type, and a type that is written is the type that is read |
| Deterministic CBOR write of a time and of a UUID | The text without tag 0, and the bytes without tag 37 | The strict encoding has no tags, and every strict check rests on that |
| Tagged union in CBOR | A definite map of one entry, in every write | serde reads a union over ciborium from such a map only |
| `max_items` | No bound by default | Memory grows in proportion to the input, so a bound on bytes bounds it |
| Limits in TOML and YAML | Checked at run time in every read | One check where a string enters the document counts its decoded bytes and reports the first string that is too long. A parser compiled for each config would be a second copy in a program with several configs |
| Declared default in a wire read | A compile error when no write takes it | A read then never blames the input for a default, and the layout has the same facts whether `decode` or `toWire` made it |
| `SortedMap` | A kind of its own in `reflect.Kind` | A walk that takes it for a list of structs counts a container that no read opens |
| Wire decoder | Holds no address inside itself | A program can move it between two calls |

## Rejected alternatives

- **An option in each read config that refuses null.** Six formats would hold one rule, and each reader would need it as a compile-time parameter.
- **A second function that writes the wire layout and copies.** The caller would choose between two, and one of them could give a span outside the region.
- **A flag for each format that says which unions it can write.** The walk needs no such list, because every self-describing format has the calls.
- **TOML tables for unions.** The pass that writes a member would depend on its value. The reader takes both forms.
- **A field's default in place of a null.** The input stated a value, and Go means the empty list.
- **Base64 as the JSON default.** A program whose peer writes another form would read wrong data without an error.
- **A field option for the text of a UUID, as `int_text` is.** A field would have two options that say how its bytes are carried.
- **`bytes = .uuid` that writes tag 37 and subtype 4 too.** The option is about formats without a byte type, and a schema with a plain `[16]u8` in CBOR would lose its form.
- **A value of `bytes` that refuses a list.** The `bytes` of a call never replaces that of a type, and formats with byte strings do not look at it.
- **An enum of text forms for an integer, as `bytes` has.** One form is in use.
- **A string for each 64-bit integer, as ProtoJSON writes.** The form would depend on the width of the type, and a program could not see it in the schema.
- **`Timestamp` with seconds and nanoseconds.** The two fields allow a value with more than a second of nanoseconds, which every use would have to check.
- **A `native` variant alone in `Value`.** A program could not write a time without choosing a format.
- **A tag 0 in the deterministic encoding.** Every strict check would have to know one tag, and a strict reader without the field would refuse the item.

## Inputs that stay refused

Encoders of other languages can write each of these. The table gives the reason to refuse it, and the way out where there is one.

| Input | Written by | Reason |
|---|---|---|
| YAML anchors and aliases | PyYAML and js-yaml, by default, for an object used twice | A short text can stand for a value of exponential size, so a read would need a bound on the expansion |
| YAML tags other than `!!binary` | serde_yaml, for a variant. PyYAML's `yaml.dump`, for Python types | The tag names a type of one program or language |
| Several documents in one input | PyYAML `safe_dump_all`, `mongodump` | A caller splits the documents |
| `NaN` and `Infinity` in JSON | Python `json` | RFC 8259 section 6 has no such numbers |
| `null` for a float field | serde_json and JavaScript, for NaN and infinity | It can stand for three values. `?f64` reads it |
| A JSON integer beyond `i128` in a `Value` | Python | `Value` has no wider integer. A typed field can be wider |
| Integer and binary keys in `SortedMap` and `Value` | Go and Python maps | Both types have text keys. A struct reads integer keys in CBOR |
| A BSON binary of the old UUID subtype 3 as a `Uuid` | Old MongoDB drivers | Its bytes have one of three orders, and the input does not say which. `bson.Element` holds it |
| CBOR bignums, decimals, sets and typed arrays other than a `Uint8Array` (tag 64) as typed fields | Go, Rust, cbor2, cbor-x | `cbor.Raw` holds them, and a `Value` keeps them as native items |
| CBOR `undefined` for null | JavaScript encoders. None is verified to write it by default | It is not null in the data model |
| A float `1.0` for an integer in MessagePack and CBOR | msgpack-python, when the program holds a float | The format has integers, and its encoders use them |
| The old raw family of MessagePack for bytes | msgpack-python with `use_bin_type=False` | Its bytes are text or not, and only the program knows |
| A lone surrogate, and text that is not UTF-8 | Python, `std.zon` | It has no UTF-8 form. A `ByteString` takes the ZON one |
| Unsorted keys, long heads, wide floats and undeclared members in a resumable read | CBOR encoders without a deterministic mode | The read is strict CBOR. Its memory is bounded because it keeps no record of keys |
