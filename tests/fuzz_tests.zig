//! Parser hardening fuzz tests for owned typed parse paths.

const std = @import("std");
const zerde = @import("zerde");

const Smith = std.testing.Smith;
const Weight = Smith.Weight;

const Role = enum {
    captain,
    navigator,
    cook,
    shipwright,
};

const Meta = struct {
    retries: u8,
    tag: []const u8,
};

const FuzzDoc = struct {
    name: []const u8,
    count: u32,
    active: bool,
    note: ?[]const u8,
    role: Role,
    samples: [3]u16,
    meta: Meta,

    pub const serde = .{
        .rename_all = .snake_case,
    };
};

const text_weights: []const Weight = &.{
    Weight.rangeAtMost(u8, 'a', 'z', 8),
    Weight.rangeAtMost(u8, 'A', 'Z', 2),
    Weight.rangeAtMost(u8, '0', '9', 3),
    Weight.value(u8, '{', 2),
    Weight.value(u8, '}', 2),
    Weight.value(u8, '[', 2),
    Weight.value(u8, ']', 2),
    Weight.value(u8, ':', 2),
    Weight.value(u8, ',', 2),
    Weight.value(u8, '=', 2),
    Weight.value(u8, '.', 2),
    Weight.value(u8, '"', 3),
    Weight.value(u8, '\n', 2),
    Weight.value(u8, '\r', 1),
    Weight.value(u8, '\t', 1),
    Weight.value(u8, ' ', 6),
    Weight.value(u8, '-', 2),
    Weight.value(u8, '_', 2),
    Weight.value(u8, '\\', 1),
};

fn fuzzTextSlice(smith: *Smith, buf: []u8) []const u8 {
    const len = smith.sliceWeightedBytes(buf, text_weights);
    return buf[0..len];
}

fn fuzzBinarySlice(smith: *Smith, buf: []u8) []const u8 {
    const len = smith.slice(buf);
    return buf[0..len];
}

fn exerciseParse(comptime Format: type, input: []const u8) !void {
    var gpa: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 64 * 1024 * 1024 };
    defer std.testing.expect(gpa.deinit() == .ok) catch @panic("leak");

    const allocator = gpa.allocator();
    var diagnostic: zerde.Diagnostic = .{};

    if (zerde.parseSliceWithDiagnostics(Format, FuzzDoc, allocator, input, &diagnostic, .{}, .{})) |parsed| {
        defer zerde.free(allocator, parsed);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        // TOML has no null, so an absent optional is left out.
        try zerde.serializeWith(Format, &out.writer, parsed, if (Format == zerde.toml) .{ .omit_null_fields = true } else .{}, .{});

        const reparsed = try zerde.parseSlice(Format, FuzzDoc, allocator, out.written());
        defer zerde.free(allocator, reparsed);

        try std.testing.expectEqualDeep(parsed, reparsed);
    } else |_| {}
}

fn makeTextHarness(comptime Format: type) type {
    return struct {
        fn run(_: void, smith: *Smith) !void {
            var buf: [512]u8 = undefined;
            try exerciseParse(Format, fuzzTextSlice(smith, &buf));
        }
    };
}

fn makeBinaryHarness(comptime Format: type) type {
    return struct {
        fn run(_: void, smith: *Smith) !void {
            var buf: [512]u8 = undefined;
            try exerciseParse(Format, fuzzBinarySlice(smith, &buf));
        }
    };
}

/// A value of any shape, as an untagged union takes it.
const FuzzValue = union(enum) {
    none: void,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    array: []const FuzzValue,
    object: zerde.SortedMap(FuzzValue),
    pub const serde = .{ .union_repr = .untagged };
};

const untagged_chunked: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 1024, .max_items = 4096 } };

/// What a value of an untagged union that was read from `input` does: it is written and read again to the same bytes, and in
/// CBOR its deterministic encoding reads the same from strict CBOR cut at one place.
fn exerciseUntagged(comptime Format: type, input: []const u8) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.testing.expect(gpa.deinit() == .ok) catch @panic("leak");
    const allocator = gpa.allocator();

    var diagnostic: zerde.Diagnostic = .{};
    const parsed = zerde.parseSliceWithDiagnostics(Format, FuzzValue, allocator, input, &diagnostic, .{}, .{}) catch return;
    defer zerde.free(allocator, parsed);

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try zerde.serialize(Format, &first.writer, parsed);
    const reparsed = try zerde.parseSlice(Format, FuzzValue, allocator, first.written());
    defer zerde.free(allocator, reparsed);
    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try zerde.serialize(Format, &second.writer, reparsed);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());

    if (Format != zerde.cbor) return;
    var canonical: std.Io.Writer.Allocating = .init(allocator);
    defer canonical.deinit();
    try zerde.serializeWith(Format, &canonical.writer, parsed, .{}, .{ .deterministic = true });
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const cut: usize = @intCast(std.hash.Wyhash.hash(0, input) % (canonical.written().len + 1));
    var decoder = zerde.resumable.Decoder(FuzzValue, .{}, untagged_chunked).init(.{}, arena_state.allocator());
    _ = try decoder.feed(canonical.written()[0..cut]);
    _ = try decoder.feed(canonical.written()[cut..]);
    const resumed = try decoder.finish();
    var third: std.Io.Writer.Allocating = .init(allocator);
    defer third.deinit();
    try zerde.serializeWith(Format, &third.writer, resumed, .{}, .{ .deterministic = true });
    try std.testing.expectEqualSlices(u8, canonical.written(), third.written());
}

fn makeUntaggedHarness(comptime Format: type, comptime binary: bool) type {
    return struct {
        fn run(_: void, smith: *Smith) !void {
            var buf: [512]u8 = undefined;
            try exerciseUntagged(Format, if (binary) fuzzBinarySlice(smith, &buf) else fuzzTextSlice(smith, &buf));
        }
    };
}

const json_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/json/wrong_type.json"),
    @embedFile("corpus_invalid/json/truncated_object.json"),
    @embedFile("corpus_invalid/json/invalid_utf8.json"),
    @embedFile("corpus_invalid/json/float_fraction_for_int.json"),
    @embedFile("corpus_invalid/json/number_overflow.json"),
    @embedFile("corpus_invalid/json/nesting_too_deep.json"),
    @embedFile("corpus_invalid/json/duplicate_unknown_key.json"),
};

const json_untagged_corpus: []const []const u8 = &.{
    @embedFile("corpus/json/union_untagged.json"),
    @embedFile("corpus_invalid/json/union_untagged_no_variant.json"),
};

const cbor_untagged_corpus: []const []const u8 = &.{
    @embedFile("corpus/cbor/union_untagged.cbor"),
    @embedFile("corpus_invalid/cbor/union_untagged_no_variant.cbor"),
};

const zon_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/zon/wrong_type.zon"),
    @embedFile("corpus_invalid/zon/truncated_object.zon"),
};

const toml_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/toml/wrong_type.toml"),
    @embedFile("corpus_invalid/toml/truncated_array.toml"),
    @embedFile("corpus_invalid/toml/unterminated_nested_array.toml"),
    @embedFile("corpus_invalid/toml/duplicate_escaped_key.toml"),
    @embedFile("corpus_invalid/toml/truncated_inline_table.toml"),
    @embedFile("corpus_invalid/toml/inline_table_missing_comma.toml"),
};

const yaml_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/yaml/wrong_type.yaml"),
    @embedFile("corpus_invalid/yaml/truncated_flow_array.yaml"),
    @embedFile("corpus_invalid/yaml/duplicate_escaped_key.yaml"),
    @embedFile("corpus_invalid/yaml/anchor.yaml"),
    @embedFile("corpus_invalid/yaml/misplaced_line.yaml"),
};

const cbor_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/cbor/wrong_type.cbor"),
    @embedFile("corpus_invalid/cbor/truncated_string.cbor"),
    @embedFile("corpus_invalid/cbor/bytes_for_text.cbor"),
    @embedFile("corpus_invalid/cbor/text_for_bytes.cbor"),
    @embedFile("corpus_invalid/cbor/invalid_utf8_text.cbor"),
    @embedFile("corpus_invalid/cbor/float_for_int.cbor"),
    @embedFile("corpus_invalid/cbor/duplicate_unknown_key.cbor"),
    @embedFile("corpus_invalid/cbor/tagged_value.cbor"),
    @embedFile("corpus_invalid/cbor/length_beyond_input.cbor"),
    @embedFile("corpus_invalid/cbor/invalid_simple_value.cbor"),
    @embedFile("corpus_invalid/cbor/nesting_too_deep.cbor"),
};

const msgpack_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/msgpack/wrong_type.msgpack"),
    @embedFile("corpus_invalid/msgpack/truncated_string.msgpack"),
    @embedFile("corpus_invalid/msgpack/duplicate_unknown_key.msgpack"),
};

const bson_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/bson/wrong_type.bson"),
    @embedFile("corpus_invalid/bson/truncated_document.bson"),
    @embedFile("corpus_invalid/bson/duplicate_unknown_key.bson"),
};

const bin_invalid_corpus: []const []const u8 = &.{
    @embedFile("corpus_invalid/bin/invalid_bool_tag.bin"),
    @embedFile("corpus_invalid/bin/truncated_string.bin"),
};

test "json parser fuzz" {
    try std.testing.fuzz({}, makeTextHarness(zerde.json).run, .{ .corpus = json_invalid_corpus });
}

test "zon parser fuzz" {
    try std.testing.fuzz({}, makeTextHarness(zerde.zon).run, .{ .corpus = zon_invalid_corpus });
}

test "toml parser fuzz" {
    try std.testing.fuzz({}, makeTextHarness(zerde.toml).run, .{ .corpus = toml_invalid_corpus });
}

test "yaml parser fuzz" {
    try std.testing.fuzz({}, makeTextHarness(zerde.yaml).run, .{ .corpus = yaml_invalid_corpus });
}

test "cbor parser fuzz" {
    try std.testing.fuzz({}, makeBinaryHarness(zerde.cbor).run, .{ .corpus = cbor_invalid_corpus });
}

test "msgpack parser fuzz" {
    try std.testing.fuzz({}, makeBinaryHarness(zerde.msgpack).run, .{ .corpus = msgpack_invalid_corpus });
}

test "bson parser fuzz" {
    try std.testing.fuzz({}, makeBinaryHarness(zerde.bson).run, .{ .corpus = bson_invalid_corpus });
}

test "bin parser fuzz" {
    try std.testing.fuzz({}, makeBinaryHarness(zerde.bin).run, .{ .corpus = bin_invalid_corpus });
}

test "json untagged union fuzz" {
    try std.testing.fuzz({}, makeUntaggedHarness(zerde.json, false).run, .{ .corpus = json_untagged_corpus });
}

test "cbor untagged union fuzz" {
    try std.testing.fuzz({}, makeUntaggedHarness(zerde.cbor, true).run, .{ .corpus = cbor_untagged_corpus });
}

// ---- canonical JSON ---------------------------------------------------------------------------------------

/// Whatever `canonicalize` accepts comes out canonical, and canonicalizing that again changes nothing; a text that is
/// canonical already comes out as it went in.
fn exerciseCanonicalize(input: []const u8) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.testing.expect(gpa.deinit() == .ok) catch @panic("leak");
    const allocator = gpa.allocator();

    if (input.len != 0 and zerde.json.isCanonical(input)) {
        const same = try zerde.json.canonicalize(allocator, input);
        defer allocator.free(same);
        try std.testing.expectEqualStrings(input, same);
    }
    const canonical = zerde.json.canonicalize(allocator, input) catch return;
    defer allocator.free(canonical);
    try zerde.json.verifyCanonical(canonical);
    const again = try zerde.json.canonicalize(allocator, canonical);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(canonical, again);
}

const canonicalize_corpus: []const []const u8 = &.{
    @embedFile("corpus/json/object_deep_mix.json"),
    @embedFile("corpus/json/object_escaped_fields.json"),
    @embedFile("corpus/json/object_numeric_fields.json"),
    @embedFile("corpus/json/array_float.json"),
    @embedFile("corpus/json/object_mixed_scalars.json"),
    @embedFile("corpus_invalid/json/duplicate_unknown_key.json"),
    @embedFile("corpus_invalid/json/invalid_utf8.json"),
    @embedFile("corpus_invalid/json/number_overflow.json"),
    @embedFile("corpus_invalid/json/nesting_too_deep.json"),
};

test "json canonicalize fuzz" {
    const Harness = struct {
        fn run(_: void, smith: *Smith) !void {
            var buf: [512]u8 = undefined;
            try exerciseCanonicalize(fuzzTextSlice(smith, &buf));
        }
    };
    try std.testing.fuzz({}, Harness.run, .{ .corpus = canonicalize_corpus });
}

/// A random JSON text with the spellings that canonicalization changes: whitespace, escapes, number forms, keys out of order.
fn randomJson(random: std.Random, out: *std.Io.Writer, depth: usize) !void {
    const choices: u32 = if (depth >= 4) 6 else 8;
    switch (random.uintLessThan(u32, choices)) {
        0 => try out.writeAll("null"),
        1 => try out.writeAll(if (random.boolean()) "true" else "false"),
        2 => try out.print("{d}", .{random.int(i32)}),
        3 => {
            const forms = [_][]const u8{ "1.0", "1E2", "-0", "0.10", "2e-3", "12300e-2", "0.000001", "1e21", "123456789.125", "1E+0", "5e-324", "0.1e1", "100e-2" };
            try out.writeAll(forms[random.uintLessThan(usize, forms.len)]);
        },
        4 => try randomString(random, out),
        5 => try out.print("{d}.{d}", .{ random.uintLessThan(u32, 1000), random.uintLessThan(u32, 1000) }),
        6 => {
            try out.writeAll("[");
            const count = random.uintLessThan(usize, 5);
            for (0..count) |index| {
                if (index != 0) try out.writeAll(if (random.boolean()) "," else " , ");
                try randomJson(random, out, depth + 1);
            }
            try out.writeAll(if (random.boolean()) "]" else " ]");
        },
        else => {
            try out.writeAll("{");
            const count = random.uintLessThan(usize, 5);
            for (0..count) |index| {
                if (index != 0) try out.writeAll(",");
                // The index keeps the keys apart; their order and spelling are random.
                const stems = [_][]const u8{ "b", "a", "\\u00e9", "\u{1f600}", "\u{fb33}", "z", "\\n" };
                try out.print("\"{s}{d}\"", .{ stems[random.uintLessThan(usize, stems.len)], index });
                try out.writeAll(if (random.boolean()) ":" else " : ");
                try randomJson(random, out, depth + 1);
            }
            try out.writeAll("}");
        },
    }
}

fn randomString(random: std.Random, out: *std.Io.Writer) !void {
    const pieces = [_][]const u8{ "a", "\\/", "\\u0041", "\\u000A", "\\n", "\\\"", "\\\\", "\u{20ac}", "\\u20ac", "\\ud83d\\ude00", "\u{1f600}", "\\u001F", "\x7f", "\\t" };
    try out.writeAll("\"");
    for (0..random.uintLessThan(usize, 6)) |_| try out.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
    try out.writeAll("\"");
}

test "canonicalize of random JSON is canonical and stable" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7493);
    const random = prng.random();
    var changed: usize = 0;
    for (0..3000) |_| {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try randomJson(random, &text.writer, 0);
        // Duplicate keys cannot occur (the index differs); every number form is exact.
        const canonical = try zerde.json.canonicalize(allocator, text.written());
        defer allocator.free(canonical);
        try zerde.json.verifyCanonical(canonical);
        if (!std.mem.eql(u8, canonical, text.written())) changed += 1;
        const again = try zerde.json.canonicalize(allocator, canonical);
        defer allocator.free(again);
        try std.testing.expectEqualStrings(canonical, again);
        // The same document through a Value and a canonical writer is the same text.
        var value = try zerde.value.parseSlice(zerde.json, allocator, text.written());
        defer value.deinit(allocator);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try zerde.value.serializeWith(allocator, zerde.json, &out.writer, value, .{ .canonical = true, .bytes = .list });
        try std.testing.expectEqualStrings(canonical, out.written());
    }
    try std.testing.expect(changed > 1000);
}

// ---- mutated documents ------------------------------------------------------------------------------------

/// `std.testing.fuzz` only replays its corpus in a plain `zig build test`, so this changes documents itself: 5,000 inputs for
/// each format, each a document truncated or with 1 to 4 bytes changed, inserted, repeated or deleted.
fn mutate(random: std.Random, out: *std.ArrayList(u8), seed: []const u8) !void {
    const gpa = std.testing.allocator;
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, seed);
    const operation = random.uintLessThan(u8, 5);
    if (operation == 0) return out.shrinkRetainingCapacity(random.uintAtMost(usize, seed.len));
    const marks = "\x00\x7f\xff\t\r\n \"'\\#&*!|>%@?-:.,=[]{}()0123456789ae";
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        const byte = if (random.boolean()) random.int(u8) else marks[random.uintLessThan(usize, marks.len)];
        if (operation == 2 or out.items.len == 0) {
            try out.insert(gpa, random.uintAtMost(usize, out.items.len), byte);
            continue;
        }
        const at = random.uintLessThan(usize, out.items.len);
        switch (operation) {
            1 => out.items[at] = byte,
            3 => try out.insert(gpa, at, out.items[at]),
            else => _ = out.orderedRemove(at),
        }
    }
}

fn exerciseMutations(comptime Format: type, documents: []const []const u8) !void {
    const gpa = std.testing.allocator;
    // The documents of the corpus are of other types, so one of the type that is read goes with them.
    var sample: std.Io.Writer.Allocating = .init(gpa);
    defer sample.deinit();
    try zerde.serialize(Format, &sample.writer, FuzzDoc{
        .name = "Franky \"Cutty\" Flam",
        .count = 34,
        .active = true,
        .note = "iron\n",
        .role = .shipwright,
        .samples = .{ 1, 2, 3 },
        .meta = .{ .retries = 3, .tag = "yes" },
    });

    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    for (0..5000) |round| {
        const pick = random.uintLessThan(usize, documents.len + 1);
        try mutate(random, &input, if (pick == documents.len) sample.written() else documents[pick]);
        exerciseParse(Format, input.items) catch |err| {
            std.debug.print("round {d}: {s} for {f}\n", .{ round, @errorName(err), std.zig.fmtString(input.items) });
            return err;
        };
    }
}

test "mutated documents in every format" {
    try exerciseMutations(zerde.json, &.{
        @embedFile("corpus/json/object_deep_mix.json"),
        @embedFile("corpus/json/object_escaped_fields.json"),
    });
    try exerciseMutations(zerde.zon, &.{
        @embedFile("corpus/zon/object_deep_mix.zon"),
    });
    try exerciseMutations(zerde.toml, &.{
        @embedFile("corpus/toml/nested_combo.toml"),
        @embedFile("corpus/toml/array_of_tables.toml"),
        @embedFile("corpus/toml/escaped_string.toml"),
        @embedFile("corpus/toml/nested_inline_arrays.toml"),
        @embedFile("corpus/toml/array_nested_objects.toml"),
        "'a b' = 'c\\'\nd = \"\"\"\ne \\\n f\"\"\"\"\ng = '''\nh'i'''\nj = { k.l = \"\\x41\\e\", # m\n n = [{}], }\n[o.p]\n[o]\nq.r = 1\n",
    });
    try exerciseMutations(zerde.yaml, &.{
        @embedFile("corpus/yaml/object_deep_mix.yaml"),
        @embedFile("corpus/yaml/object_sequence_objects.yaml"),
        @embedFile("corpus/yaml/nested_inline_arrays.yaml"),
        @embedFile("corpus/yaml/string_quoted.yaml"),
    });
    try exerciseMutations(zerde.cbor, &.{
        @embedFile("corpus/cbor/object_nested.cbor"),
    });
    try exerciseMutations(zerde.msgpack, &.{
        @embedFile("corpus/msgpack/object_nested.msgpack"),
    });
    try exerciseMutations(zerde.bson, &.{
        @embedFile("corpus/bson/nested_document.bson"),
    });
    try exerciseMutations(zerde.bin, &.{
        @embedFile("corpus/bin/object_nested.bin"),
    });
}
