//! Invalid-input corpus coverage.

const zerde = @import("zerde");
const invalid = @import("invalid_support.zig");

const CountDoc = struct {
    count: u32,
};

const NameDoc = struct {
    name: []const u8,
};

const FloatDoc = struct {
    value: f64,
};

const UntaggedNumber = union(enum) {
    integer: i64,
    float: f64,
    pub const serde = .{ .union_repr = .untagged };
};

const BlobDoc = struct {
    id: u8,
    data: zerde.ByteString,
};

/// Reads one field and skips the rest, so a fixture can put its fault in a field nobody asked for.
const ProbeDoc = struct {
    a: ?u8 = null,
};

test "invalid json corpus: wrong_type.json" {
    try invalid.expectTextParseFails(zerde.json, CountDoc, "wrong_type.json", @embedFile("corpus_invalid/json/wrong_type.json"), .{}, .{});
}

test "invalid json corpus: truncated_object.json" {
    try invalid.expectTextParseFails(zerde.json, CountDoc, "truncated_object.json", @embedFile("corpus_invalid/json/truncated_object.json"), .{}, .{});
}

test "invalid zon corpus: wrong_type.zon" {
    try invalid.expectTextParseFails(zerde.zon, CountDoc, "wrong_type.zon", @embedFile("corpus_invalid/zon/wrong_type.zon"), .{}, .{});
}

test "invalid zon corpus: truncated_object.zon" {
    try invalid.expectTextParseFails(zerde.zon, CountDoc, "truncated_object.zon", @embedFile("corpus_invalid/zon/truncated_object.zon"), .{}, .{});
}

test "invalid toml corpus: wrong_type.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "wrong_type.toml", @embedFile("corpus_invalid/toml/wrong_type.toml"), .{}, .{});
}

test "invalid toml corpus: truncated_array.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "truncated_array.toml", @embedFile("corpus_invalid/toml/truncated_array.toml"), .{}, .{});
}

test "invalid toml corpus: truncated_inline_table.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "truncated_inline_table.toml", @embedFile("corpus_invalid/toml/truncated_inline_table.toml"), .{}, .{});
}

test "invalid toml corpus: inline_table_missing_comma.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "inline_table_missing_comma.toml", @embedFile("corpus_invalid/toml/inline_table_missing_comma.toml"), .{}, .{});
}

test "invalid toml corpus: unterminated_nested_array.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "unterminated_nested_array.toml", @embedFile("corpus_invalid/toml/unterminated_nested_array.toml"), .{}, .{});
}

test "invalid toml corpus: duplicate_escaped_key.toml" {
    try invalid.expectTextParseFails(zerde.toml, CountDoc, "duplicate_escaped_key.toml", @embedFile("corpus_invalid/toml/duplicate_escaped_key.toml"), .{}, .{});
}

test "invalid yaml corpus: wrong_type.yaml" {
    try invalid.expectTextParseFails(zerde.yaml, CountDoc, "wrong_type.yaml", @embedFile("corpus_invalid/yaml/wrong_type.yaml"), .{}, .{});
}

test "invalid yaml corpus: truncated_flow_array.yaml" {
    try invalid.expectTextParseFails(zerde.yaml, CountDoc, "truncated_flow_array.yaml", @embedFile("corpus_invalid/yaml/truncated_flow_array.yaml"), .{}, .{});
}

test "invalid yaml corpus: duplicate_escaped_key.yaml" {
    try invalid.expectTextParseFails(zerde.yaml, CountDoc, "duplicate_escaped_key.yaml", @embedFile("corpus_invalid/yaml/duplicate_escaped_key.yaml"), .{}, .{});
}

test "invalid yaml corpus: anchor.yaml" {
    try invalid.expectTextParseFails(zerde.yaml, CountDoc, "anchor.yaml", @embedFile("corpus_invalid/yaml/anchor.yaml"), .{}, .{});
}

test "invalid yaml corpus: misplaced_line.yaml" {
    try invalid.expectTextParseFails(zerde.yaml, CountDoc, "misplaced_line.yaml", @embedFile("corpus_invalid/yaml/misplaced_line.yaml"), .{}, .{});
}

test "invalid cbor corpus: wrong_type.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, u32, "wrong_type.cbor", @embedFile("corpus_invalid/cbor/wrong_type.cbor"), .{}, .{});
}

test "invalid cbor corpus: truncated_string.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, []const u8, "truncated_string.cbor", @embedFile("corpus_invalid/cbor/truncated_string.cbor"), .{}, .{});
}

test "invalid msgpack corpus: wrong_type.msgpack" {
    try invalid.expectBinaryParseFails(zerde.msgpack, u32, "wrong_type.msgpack", @embedFile("corpus_invalid/msgpack/wrong_type.msgpack"), .{}, .{});
}

test "invalid msgpack corpus: truncated_string.msgpack" {
    try invalid.expectBinaryParseFails(zerde.msgpack, []const u8, "truncated_string.msgpack", @embedFile("corpus_invalid/msgpack/truncated_string.msgpack"), .{}, .{});
}

test "invalid msgpack corpus: duplicate_unknown_key.msgpack" {
    try invalid.expectBinaryParseFails(zerde.msgpack, ProbeDoc, "duplicate_unknown_key.msgpack", @embedFile("corpus_invalid/msgpack/duplicate_unknown_key.msgpack"), .{}, .{});
}

test "invalid bson corpus: wrong_type.bson" {
    try invalid.expectBinaryParseFails(zerde.bson, CountDoc, "wrong_type.bson", @embedFile("corpus_invalid/bson/wrong_type.bson"), .{}, .{});
}

test "invalid bson corpus: truncated_document.bson" {
    try invalid.expectBinaryParseFails(zerde.bson, CountDoc, "truncated_document.bson", @embedFile("corpus_invalid/bson/truncated_document.bson"), .{}, .{});
}

test "invalid bson corpus: duplicate_unknown_key.bson" {
    try invalid.expectBinaryParseFails(zerde.bson, ProbeDoc, "duplicate_unknown_key.bson", @embedFile("corpus_invalid/bson/duplicate_unknown_key.bson"), .{}, .{});
}

test "invalid bin corpus: invalid_bool_tag.bin" {
    try invalid.expectBinaryParseFails(zerde.bin, bool, "invalid_bool_tag.bin", @embedFile("corpus_invalid/bin/invalid_bool_tag.bin"), .{}, .{});
}

test "invalid bin corpus: truncated_string.bin" {
    try invalid.expectBinaryParseFails(zerde.bin, []const u8, "truncated_string.bin", @embedFile("corpus_invalid/bin/truncated_string.bin"), .{}, .{});
}

test "invalid cbor corpus: bytes_for_text.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, NameDoc, "bytes_for_text.cbor", @embedFile("corpus_invalid/cbor/bytes_for_text.cbor"), .{}, .{});
}

test "invalid cbor corpus: text_for_bytes.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, BlobDoc, "text_for_bytes.cbor", @embedFile("corpus_invalid/cbor/text_for_bytes.cbor"), .{}, .{});
}

test "invalid cbor corpus: invalid_utf8_text.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, NameDoc, "invalid_utf8_text.cbor", @embedFile("corpus_invalid/cbor/invalid_utf8_text.cbor"), .{}, .{});
}

test "invalid cbor corpus: float_for_int.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, CountDoc, "float_for_int.cbor", @embedFile("corpus_invalid/cbor/float_for_int.cbor"), .{}, .{});
}

test "invalid cbor corpus: duplicate_unknown_key.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, ProbeDoc, "duplicate_unknown_key.cbor", @embedFile("corpus_invalid/cbor/duplicate_unknown_key.cbor"), .{}, .{});
}

test "invalid cbor corpus: tagged_value.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, CountDoc, "tagged_value.cbor", @embedFile("corpus_invalid/cbor/tagged_value.cbor"), .{}, .{});
}

test "invalid cbor corpus: length_beyond_input.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, []const u16, "length_beyond_input.cbor", @embedFile("corpus_invalid/cbor/length_beyond_input.cbor"), .{}, .{});
}

test "invalid cbor corpus: invalid_simple_value.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, ProbeDoc, "invalid_simple_value.cbor", @embedFile("corpus_invalid/cbor/invalid_simple_value.cbor"), .{}, .{});
}

test "invalid cbor corpus: nesting_too_deep.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, ProbeDoc, "nesting_too_deep.cbor", @embedFile("corpus_invalid/cbor/nesting_too_deep.cbor"), .{}, .{});
}

test "invalid json corpus: invalid_utf8.json" {
    try invalid.expectTextParseFails(zerde.json, NameDoc, "invalid_utf8.json", @embedFile("corpus_invalid/json/invalid_utf8.json"), .{}, .{});
}

test "invalid json corpus: float_fraction_for_int.json" {
    try invalid.expectTextParseFails(zerde.json, CountDoc, "float_fraction_for_int.json", @embedFile("corpus_invalid/json/float_fraction_for_int.json"), .{}, .{});
}

test "invalid json corpus: duplicate_unknown_key.json" {
    try invalid.expectTextParseFails(zerde.json, ProbeDoc, "duplicate_unknown_key.json", @embedFile("corpus_invalid/json/duplicate_unknown_key.json"), .{}, .{});
}

test "invalid json corpus: number_overflow.json" {
    try invalid.expectTextParseFails(zerde.json, FloatDoc, "number_overflow.json", @embedFile("corpus_invalid/json/number_overflow.json"), .{}, .{});
}

test "invalid json corpus: nesting_too_deep.json" {
    try invalid.expectTextParseFails(zerde.json, ProbeDoc, "nesting_too_deep.json", @embedFile("corpus_invalid/json/nesting_too_deep.json"), .{}, .{});
}

test "invalid json corpus: union_untagged_no_variant.json" {
    try invalid.expectTextParseFails(zerde.json, UntaggedNumber, "union_untagged_no_variant.json", @embedFile("corpus_invalid/json/union_untagged_no_variant.json"), .{}, .{});
}

test "invalid cbor corpus: union_untagged_no_variant.cbor" {
    try invalid.expectBinaryParseFails(zerde.cbor, UntaggedNumber, "union_untagged_no_variant.cbor", @embedFile("corpus_invalid/cbor/union_untagged_no_variant.cbor"), .{}, .{});
}
