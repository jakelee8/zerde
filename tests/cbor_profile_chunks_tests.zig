//! The CBOR profile options in a resumable read and a pull reader, which see a key before its item is whole.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
const readInChunks = support.readInChunks;
const wholeOutcome = support.wholeOutcome;
const chunkedOutcome = support.chunkedOutcome;
const Probe = support.Probe;
const expectRefusedInChunks = support.expectRefusedInChunks;
const ProfileText = support.ProfileText;
const ProfileInt = support.ProfileInt;
const ProfileUnion = support.ProfileUnion;
const ProfileLabels = support.ProfileLabels;
const ProfileBoxed = support.ProfileBoxed;
const ProfileNull = support.ProfileNull;
const ProfileBool = support.ProfileBool;
const lenient_and_strict = support.lenient_and_strict;
const expectProfile = support.expectProfile;
const expectValueProfile = support.expectValueProfile;
const expectPullProfile = support.expectPullProfile;
const ProfileBoxedInt = support.ProfileBoxedInt;

const ProfileScalars = struct {
    b: bool,
    n: ?u8 = null,
    pub const serde = .{ .deny_unknown_fields = true };
};

// ---- profile options: `allowed_tags`, `allowed_key_kinds`, `allowed_simple_values` --------------------------------------------

test "a resumable read honours allowed_key_kinds in a struct, a union, a SortedMap and a Raw item, as the whole read does" {
    const text_only: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const integers: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .unsigned, .negative } };
    try expectRefusedInChunks(ProfileInt, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x01, 0x01 });
    try expectRefusedInChunks(ProfileUnion, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x02, 0x01 });
    try expectRefusedInChunks(ProfileBoxed, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
    try expectRefusedInChunks(ProfileBoxed, .{}, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xa1, 0x41, 0x61, 0x0a, 0x00 });
    try expectRefusedInChunks(ProfileText, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileUnion, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileBoxedInt, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0xa1, 0x61, 'y', 0x0a });
    try expectRefusedInChunks(ProfileBoxedInt, .{}, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0x82, 0xa1, 0x61, 'y', 0x0a, 0x00 });
    // What the lists admit reads as the whole read does, for the input cut at every offset.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{
        .{ ProfileText, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileUnion, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileLabels, text_only, &[_]u8{ 0xa1, 0x61, 'a', 0x01 } },
        .{ ProfileBoxed, text_only, &[_]u8{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xa1, 0x61, 'y', 0x0a, 0x00 } },
        .{ ProfileInt, integers, &[_]u8{ 0xa1, 0x01, 0x01 } },
        .{ ProfileUnion, integers, &[_]u8{ 0xa1, 0x02, 0x01 } },
        .{ ProfileBoxedInt, integers, &[_]u8{ 0xa1, 0x01, 0xa1, 0x20, 0x0a } },
    }) |case| {
        const whole = try zerde.cbor.parseSliceWith(case[0], arena, case[2], .{}, case[1]);
        for (0..case[2].len + 1) |cut| {
            const got = try readInChunks(case[0], .{}, case[1], arena, case[2], &.{cut});
            try std.testing.expectEqualDeep(whole, got);
        }
    }
}

test "allowed_simple_values refuses null and a bool in a typed field and in the pull reader and the resumable read" {
    inline for (lenient_and_strict) |mode| {
        const booleans: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &.{.boolean} };
        const nulls: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &.{.null_value} };
        try expectProfile(ProfileNull, booleans, error.UnexpectedToken, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileNull, booleans, null, &.{ 0xa1, 0x61, 'n', 0x01 });
        try expectProfile(ProfileNull, nulls, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileBool, nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'b', 0xf5 });
        try expectProfile(ProfileBool, nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'b', 0xf4 });
        try expectProfile(ProfileBool, booleans, null, &.{ 0xa1, 0x61, 'b', 0xf5 });
        try expectValueProfile(booleans, error.UnexpectedToken, &.{ 0xa1, 0x61, 'a', 0xf6 });
        try expectValueProfile(nulls, error.UnexpectedToken, &.{ 0xa1, 0x61, 'a', 0xf5 });
        try expectValueProfile(nulls, null, &.{ 0xa1, 0x61, 'a', 0xf6 });
        try expectPullProfile(booleans, error.UnexpectedToken, &.{0xf6});
        try expectPullProfile(nulls, error.UnexpectedToken, &.{0xf5});
        try expectPullProfile(booleans, null, &.{0xf5});
        try expectPullProfile(nulls, null, &.{0xf6});
    }
    const booleans: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.boolean} };
    const nulls: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.null_value} };
    // Keys in encoded order, "b" and "n".
    try expectRefusedInChunks(ProfileScalars, .{}, booleans, error.UnexpectedToken, &.{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 });
    try expectRefusedInChunks(ProfileScalars, .{}, nulls, error.UnexpectedToken, &.{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 });
    try expectRefusedInChunks(ProfileBoxed, .{}, booleans, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xf5, 0xf7 });
    try expectRefusedInChunks(ProfileBoxed, .{}, booleans, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0xf6, 0x0a });
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const both: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{ .boolean, .null_value } };
    const input = [_]u8{ 0xa2, 0x61, 'b', 0xf5, 0x61, 'n', 0xf6 };
    const whole = try zerde.cbor.parseSliceWith(ProfileScalars, arena_state.allocator(), &input, .{}, both);
    for (0..input.len + 1) |cut| {
        try std.testing.expectEqualDeep(whole, try readInChunks(ProfileScalars, .{}, both, arena_state.allocator(), &input, &.{cut}));
    }
}

/// The whole strict read and the resumable read agree on `input` for the input cut at every offset: the same error, or equal values.
fn expectSameAtEveryCut(comptime T: type, comptime read_cfg: anytype, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = wholeOutcome(T, .{}, read_cfg, arena, input);
    for (0..input.len + 1) |cut| {
        const got = chunkedOutcome(T, .{}, read_cfg, arena, input, &.{cut});
        switch (whole) {
            .err => |expected| if (got != .err or got.err != expected) {
                std.debug.print("cut {d}: whole {s}, chunks {s}\n", .{ cut, @errorName(expected), if (got == .err) @errorName(got.err) else "a value" });
                return error.TestUnexpectedResult;
            },
            .value => |expected| {
                if (got != .value) {
                    std.debug.print("cut {d}: whole read a value, chunks {s}\n", .{ cut, @errorName(got.err) });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectEqualDeep(expected, got.value);
            },
        }
    }
}

test "a resumable read checks a key's head before its kind, as the whole read does, at every cut" {
    const text_only: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const integers: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .unsigned, .negative } };
    // A head longer than it needs to be, an indefinite key, a float that is not in its shortest width, a tag, :
    // each is refused for its head before the key's kind is judged.
    const keys = [_][]const u8{
        &.{ 0x18, 0x01 },
        &.{ 0x7f, 0x61, 'a', 0xff },
        &.{ 0xfb, 0x3f, 0xf8, 0, 0, 0, 0, 0, 0 },
        &.{ 0xc1, 0x61, 'a' },
        &.{ 0xd9, 0xd9, 0xf7, 0x61, 'a' },
        &.{ 0x61, 'a' },
    };
    for (keys) |key| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, 0xa1);
        try input.appendSlice(allocator, key);
        try input.append(allocator, 0x01);
        try expectSameAtEveryCut(ProfileText, text_only, input.items);
        try expectSameAtEveryCut(ProfileText, integers, input.items);
        try expectSameAtEveryCut(ProfileInt, text_only, input.items);
        try expectSameAtEveryCut(ProfileUnion, text_only, input.items);
        try expectSameAtEveryCut(ProfileUnion, integers, input.items);
        try expectSameAtEveryCut(ProfileLabels, text_only, input.items);
        try expectSameAtEveryCut(ProfileLabels, integers, input.items);
    }
    // The error each of them is: the head's, not the kind's.
    try expectRefusedInChunks(ProfileInt, .{}, text_only, error.NonDeterministicEncoding, &.{ 0xa1, 0x18, 0x01, 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, integers, error.NonDeterministicEncoding, &.{ 0xa1, 0x7f, 0x61, 'a', 0xff, 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x01 });
}

test "a resumable read takes an undefined or unassigned simple key as a key of another kind, as the whole read does" {
    // A struct refuses it as an unknown field and a union as a type error; the whole read and the resumable read agree.
    const plain: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict };
    for ([_][]const u8{ &.{0xf7}, &.{0xf0}, &.{ 0xf8, 0x20 } }) |key| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, 0xa1);
        try input.appendSlice(allocator, key);
        try input.append(allocator, 0x01);
        try expectRefusedInChunks(ProfileText, .{}, plain, error.UnknownField, input.items);
        try expectRefusedInChunks(ProfileUnion, .{}, plain, error.UnexpectedType, input.items);
        try expectSameAtEveryCut(ProfileLabels, plain, input.items);
    }
}

test "a struct key that a profile option refuses is an unknown field to the resumable read, where the whole read reports the option's error" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nulls: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.null_value} };
    const text_or_map: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{ .text, .map } };
    // A boolean key under a list without booleans; a map key whose own key (an integer) the list refuses.
    const whole_a = wholeOutcome(ProfileText, .{}, nulls, arena, &.{ 0xa1, 0xf4, 0x01 });
    try std.testing.expectEqual(error.UnexpectedToken, whole_a.err);
    const whole_b = wholeOutcome(ProfileText, .{}, text_or_map, arena, &.{ 0xa1, 0xa1, 0x01, 0x01, 0x01 });
    try std.testing.expectEqual(error.UnexpectedType, whole_b.err);
    for (0..6) |cut| {
        const a = chunkedOutcome(ProfileText, .{}, nulls, arena, &.{ 0xa1, 0xf4, 0x01 }, &.{@min(cut, 3)});
        try std.testing.expectEqual(error.UnknownField, a.err);
        const b = chunkedOutcome(ProfileText, .{}, text_or_map, arena, &.{ 0xa1, 0xa1, 0x01, 0x01, 0x01 }, &.{cut});
        try std.testing.expectEqual(error.UnknownField, b.err);
    }
}

test "the pull reader counts each head of a key behind tag 55799 once for max_items" {
    // {55799("a"): 5} has 4 heads; each further tag is one more.
    try expectPullProfile(.{ .limits = .{ .max_items = 4 } }, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .limits = .{ .max_items = 3 } }, error.TooManyItems, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .limits = .{ .max_items = 6 } }, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .limits = .{ .max_items = 5 } }, error.TooManyItems, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x05 });
    // Without a tag, as before.
    try expectPullProfile(.{ .limits = .{ .max_items = 3 } }, null, &.{ 0xa1, 0x61, 'a', 0x05 });
    try expectPullProfile(.{ .limits = .{ .max_items = 2 } }, error.TooManyItems, &.{ 0xa1, 0x61, 'a', 0x05 });
}

test "a key behind a long run of tags is recorded without recursion" {
    // {"x": {[1(1(1(... 0))): 1}}: the skipped map's key is an array holding a long run of tags, which is recorded in
    // its canonical form. A recursion per tag overflows the stack of a Debug build well before this length.
    const run = 200_000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'x', 0xa1, 0x81 });
    try input.appendNTimes(allocator, 0xc1, run);
    try input.appendSlice(allocator, &.{ 0x00, 0x01 });
    try expectProfile(Probe, .{}, null, input.items);
    // The same with 55799, which the record leaves out, so the key repeats the key without it.
    var repeated: std.ArrayList(u8) = .empty;
    defer repeated.deinit(allocator);
    try repeated.appendSlice(allocator, &.{ 0xa1, 0x61, 'x', 0xa2, 0x81, 0x00, 0x01 });
    try repeated.append(allocator, 0x81);
    for (0..run / 3) |_| try repeated.appendSlice(allocator, &.{ 0xd9, 0xd9, 0xf7 });
    try repeated.appendSlice(allocator, &.{ 0x00, 0x02 });
    try expectProfile(Probe, .{}, error.DuplicateField, repeated.items);
}

test "the pull reader takes a key behind tag 55799 as a repeat of the key without it" {
    const repeats = [_][]const u8{
        &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x02 },
        &.{ 0xa2, 0xd9, 0xd9, 0xf7, 0x61, 'a', 0x01, 0x61, 'a', 0x02 },
        &.{ 0xa2, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0x00, 0x02 },
        &.{ 0xa2, 0xf9, 0x00, 0x00, 0x01, 0xd9, 0xd9, 0xf7, 0xf9, 0x80, 0x00, 0x02 },
    };
    for (repeats) |input| try expectPullProfile(.{}, error.DuplicateField, input);
    // Different keys are read, tagged or not.
    try expectPullProfile(.{}, null, &.{ 0xa2, 0x61, 'a', 0x01, 0xd9, 0xd9, 0xf7, 0x61, 'b', 0x02 });
}

test "a Raw item with two faults: the resumable read reports its head, length or limit fault, the whole read the key-order or repeated-key fault before it" {
    const raw = [_]u8{ 0xa1, 0x63, 'r', 'a', 'w' };
    const strict_text: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    const strict_booleans: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_simple_values = &.{.boolean} };
    const strict_zero: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .refuse_negative_zero = true };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Keys out of order, then an integer key the list refuses (R1); keys out of order, then a null the list refuses (R2);
    // keys out of order, then -0.0 (R3); a repeated key, then an integer key the list refuses (R4).
    const r1 = raw ++ [_]u8{ 0xa3, 0x61, 'b', 0x00, 0x61, 'a', 0x00, 0x00, 0x00 };
    const r2 = raw ++ [_]u8{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0xf6 };
    const r3 = raw ++ [_]u8{ 0xa2, 0x61, 'b', 0x00, 0x61, 'a', 0xf9, 0x80, 0x00 };
    const r4 = raw ++ [_]u8{ 0xa3, 0x61, 'a', 0x00, 0x61, 'a', 0x00, 0x00, 0x00 };
    const wholes = [_]anyerror{
        wholeOutcome(ProfileBoxed, .{}, strict_text, arena, &r1).err,
        wholeOutcome(ProfileBoxed, .{}, strict_booleans, arena, &r2).err,
        wholeOutcome(ProfileBoxed, .{}, strict_zero, arena, &r3).err,
        wholeOutcome(ProfileBoxed, .{}, strict_text, arena, &r4).err,
    };
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[0]);
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[1]);
    try std.testing.expectEqual(error.NonDeterministicEncoding, wholes[2]);
    try std.testing.expectEqual(error.DuplicateField, wholes[3]);
    // The resumable read refuses all four too, at every cut, with the fault its scan meets first.
    for (0..r1.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedType, chunkedOutcome(ProfileBoxed, .{}, strict_text, arena, &r1, &.{cut}).err);
    for (0..r2.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedToken, chunkedOutcome(ProfileBoxed, .{}, strict_booleans, arena, &r2, &.{cut}).err);
    for (0..r3.len + 1) |cut| try std.testing.expectEqual(error.NegativeZero, chunkedOutcome(ProfileBoxed, .{}, strict_zero, arena, &r3, &.{cut}).err);
    for (0..r4.len + 1) |cut| try std.testing.expectEqual(error.UnexpectedType, chunkedOutcome(ProfileBoxed, .{}, strict_text, arena, &r4, &.{cut}).err);
}
