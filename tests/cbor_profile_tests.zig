//! The CBOR read options that narrow what may appear: tags, kinds of keys and simple values.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const strict = support.strict;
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

// ---- profile options: `allowed_tags`, `allowed_key_kinds`, `allowed_simple_values` --------------------------------------------

test "allowed_tags refuses a tag outside the list wherever it is, and an empty list refuses 55799 too" {
    inline for (lenient_and_strict) |mode| {
        const none: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_tags = &.{} };
        // A skipped value, a skipped key, a Raw item at the root of its field and inside an array.
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0x81, 0xd9, 0xd9, 0xf7, 0x00 });
        try expectProfile(Probe, none, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
        try expectProfile(ProfileBoxed, none, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
        try expectProfile(ProfileBoxed, none, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0xd9, 0xd9, 0xf7, 0x00 });
        // A typed field, a pull-reader event.
        try expectProfile(ProfileText, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
        try expectProfile(ProfileText, none, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x01 });
        try expectPullProfile(none, error.UnexpectedTag, &.{ 0xd9, 0xd9, 0xf7, 0x00 });
        try expectPullProfile(none, error.UnexpectedTag, &.{ 0x81, 0xc1, 0x00 });
        // No tag, no refusal.
        try expectProfile(Probe, none, null, &.{ 0xa1, 0x61, 'x', 0x81, 0x00 });
        try expectProfile(ProfileBoxed, none, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0x00 });
        try expectPullProfile(none, null, &.{ 0x81, 0x00 });
    }
    // The default reads 55799 and a skipped tag in lenient mode.
    try expectProfile(ProfileText, .{}, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    try expectProfile(Probe, .{}, null, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(ProfileText, .{ .allowed_tags = null }, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
}

test "allowed_tags only narrows: a listed tag is read where a tag is read without the list" {
    const one: zerde.cbor.ReadConfig = .{ .allowed_tags = &.{1} };
    // In a skipped value, a skipped key, and a Raw item (alone and nested) tag 1 is read and tag 0 is refused.
    try expectProfile(Probe, one, null, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(Probe, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc0, 0x00 });
    try expectProfile(Probe, one, null, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, one, error.UnexpectedTag, &.{ 0xa1, 0xc0, 0x61, 'x', 0x00 });
    try expectProfile(ProfileBoxed, one, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
    try expectProfile(ProfileBoxed, one, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xc1, 0x00, 0xc1, 0x01 });
    try expectProfile(ProfileBoxed, one, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x82, 0xc1, 0x00, 0xc0, 0x01 });
    // A typed field still refuses tag 1, and the list does not admit 55799 into one.
    try expectProfile(ProfileText, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xc1, 0x01 });
    try expectProfile(ProfileText, one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    // 55799 listed: a typed field reads through it in lenient mode, as it does by default, and a skipped one is read.
    const described: zerde.cbor.ReadConfig = .{ .allowed_tags = &.{55799} };
    try expectProfile(ProfileText, described, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    try expectProfile(Probe, described, null, &.{ 0xa1, 0x61, 'x', 0xd9, 0xd9, 0xf7, 0x00 });
    try expectProfile(Probe, described, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    // A union key and a `SortedMap` key read through 55799 only, so tag 1 is refused there though the list has it.
    try expectProfile(ProfileUnion, one, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectProfile(ProfileLabels, one, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A struct key that is no field is skipped, so there tag 1 is read; with unknown fields denied it is an unknown field.
    try expectProfile(ProfileBoxed, one, error.UnknownField, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A strict read refuses every tag whatever the list says.
    const strict_one: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_tags = &.{ 1, 55799 } };
    try expectProfile(Probe, strict_one, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 });
    try expectProfile(ProfileBoxed, strict_one, error.UnexpectedTag, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xc1, 0x00 });
    // A tag number past 32 bits and a list held in a `ReadConfig` (a slice) are matched the same way.
    const wide: zerde.cbor.ReadConfig = .{ .allowed_tags = &[_]u64{ 0x1_0000_0000, 7 } };
    try expectProfile(Probe, wide, null, &.{ 0xa1, 0x61, 'x', 0xdb, 0, 0, 0, 1, 0, 0, 0, 0, 0x00 });
    try expectProfile(Probe, wide, null, &.{ 0xa1, 0x61, 'x', 0xc7, 0x00 });
    try expectProfile(Probe, wide, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xc8, 0x00 });
    try expectProfile(Probe, wide, error.UnexpectedTag, &.{ 0xa1, 0x61, 'x', 0xdb, 0, 0, 0, 2, 0, 0, 0, 0, 0x00 });
}

/// One key of each kind, then the value 0x0a: a map of one entry for `Probe`, which skips a key that is not its field.
const key_of_kind = [_]struct { kind: zerde.cbor.MapKeyKind, key: []const u8 }{
    .{ .kind = .unsigned, .key = &.{0x00} },
    .{ .kind = .negative, .key = &.{0x20} },
    .{ .kind = .bytes, .key = &.{ 0x41, 0x61 } },
    .{ .kind = .text, .key = &.{ 0x61, 'x' } },
    .{ .kind = .array, .key = &.{0x80} },
    .{ .kind = .map, .key = &.{0xa0} },
    .{ .kind = .simple, .key = &.{0xf4} },
    .{ .kind = .float, .key = &.{ 0xf9, 0x3c, 0x00 } },
    .{ .kind = .tagged, .key = &.{ 0xc1, 0x00 } },
};

test "allowed_key_kinds admits exactly the kinds it lists, for every kind of key" {
    inline for (lenient_and_strict) |mode| {
        inline for (comptime std.enums.values(zerde.cbor.MapKeyKind)) |listed| {
            const cfg: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{listed} };
            for (key_of_kind) |case| {
                var input: std.ArrayList(u8) = .empty;
                defer input.deinit(allocator);
                try input.append(allocator, 0xa1);
                try input.appendSlice(allocator, case.key);
                try input.append(allocator, 0x0a);
                // A strict read has no tag, so a tagged key is `UnexpectedTag` there whatever the list.
                const expected: ?anyerror = if (case.kind == .tagged and mode == .strict) error.UnexpectedTag else if (case.kind == listed) null else error.UnexpectedType;
                try expectProfile(Probe, cfg, expected, input.items);
            }
        }
    }
}

test "allowed_key_kinds refuses a key of another kind in a struct, a union, a skipped value, a Raw item and the pull reader, whatever the schema" {
    inline for (lenient_and_strict) |mode| {
        const text_only: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_key_kinds = &.{.text} };
        // An integer key is refused even where it names a declared integer field or variant.
        try expectProfile(ProfileInt, text_only, error.UnexpectedType, &.{ 0xa1, 0x01, 0x01 });
        try expectProfile(ProfileUnion, text_only, error.UnexpectedType, &.{ 0xa1, 0x02, 0x01 });
        try expectProfile(Probe, text_only, error.UnexpectedType, &.{ 0xa1, 0x61, 'x', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, text_only, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81, 0xa1, 0x20, 0x0a });
        try expectPullProfile(text_only, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
        try expectPullProfile(text_only, error.UnexpectedType, &.{ 0x81, 0xa1, 0x41, 0x61, 0x0a });
        // A text key is read in each of them.
        try expectProfile(ProfileText, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileUnion, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(Probe, text_only, null, &.{ 0xa1, 0x61, 'x', 0xa1, 0x61, 'y', 0x0a });
        try expectProfile(ProfileBoxed, text_only, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x61, 'y', 0x0a });
        try expectPullProfile(text_only, null, &.{ 0xa1, 0x61, 'a', 0x0a });

        // Integer keys only: a text key is refused in a struct, a union, a `SortedMap`, a dynamic `Value`, a skipped
        // value and a Raw item.
        const integers: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_key_kinds = &.{ .unsigned, .negative } };
        try expectProfile(ProfileText, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileInt, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileUnion, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(ProfileLabels, integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectValueProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectProfile(Probe, integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0xa1, 0x61, 'y', 0x0a });
        try expectProfile(ProfileBoxedInt, integers, error.UnexpectedType, &.{ 0xa1, 0x01, 0xa1, 0x61, 'y', 0x0a });
        try expectPullProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x61, 'a', 0x0a });
        // An integer key is read in each of them.
        try expectProfile(ProfileInt, integers, null, &.{ 0xa1, 0x01, 0x01 });
        try expectProfile(ProfileUnion, integers, null, &.{ 0xa1, 0x02, 0x01 });
        try expectProfile(Probe, integers, null, &.{ 0xa1, 0x20, 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxedInt, integers, null, &.{ 0xa1, 0x01, 0xa1, 0x20, 0x0a });
        try expectPullProfile(integers, null, &.{ 0xa1, 0x00, 0x0a });
        // A `SortedMap` and a `Value` read a text key only, so an integer-only list reads neither of them.
        try expectProfile(ProfileLabels, integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0x01 });
        try expectValueProfile(integers, error.UnexpectedType, &.{ 0xa1, 0x00, 0x01 });
        // A `SortedMap` and a `Value` read text keys under a list that has them.
        try expectProfile(ProfileLabels, text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
        try expectValueProfile(text_only, null, &.{ 0xa1, 0x61, 'a', 0x01 });
    }
}

test "tag 55799 on a key is a tag first and then a key of the kind it wraps" {
    const text_55799 = [_]u8{ 0xd9, 0xd9, 0xf7, 0x61, 'a' };
    // A profile with no tags refuses it as a tag, in every place a key is read.
    const profile: zerde.cbor.ReadConfig = .{ .allowed_tags = &.{}, .allowed_key_kinds = &.{ .unsigned, .negative, .text }, .allowed_simple_values = &.{ .boolean, .null_value } };
    try expectProfile(Probe, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileText, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileUnion, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, profile, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileBoxed, profile, error.UnexpectedTag, &(.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1 } ++ text_55799 ++ .{0x01}));
    // With tags unrestricted, the key is the text key it wraps: the kind list sees `text`.
    const text_only: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &.{.text} };
    try expectProfile(Probe, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileUnion, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, text_only, null, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileBoxed, text_only, null, &(.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1 } ++ text_55799 ++ .{0x01}));
    const integers: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &.{ .unsigned, .negative } };
    try expectProfile(Probe, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x00}));
    try expectProfile(ProfileUnion, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    try expectProfile(ProfileLabels, integers, error.UnexpectedType, &(.{0xa1} ++ text_55799 ++ .{0x01}));
    // 55799 around an integer key is an integer key.
    try expectProfile(Probe, integers, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0x00, 0x0a });
    // A key with any other tag is `tagged`, also when 55799 is inside it; `tagged` listed admits it, in a skipped key.
    const no_tagged: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &.{ .unsigned, .negative, .text } };
    try expectProfile(Probe, no_tagged, error.UnexpectedType, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, no_tagged, error.UnexpectedType, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xc1, 0x61, 'x', 0x00 });
    const with_tagged: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &.{ .text, .tagged } };
    try expectProfile(Probe, with_tagged, null, &.{ 0xa1, 0xc1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, with_tagged, null, &.{ 0xa1, 0xd9, 0xd9, 0xf7, 0xc1, 0x61, 'x', 0x00 });
    // A union or `SortedMap` key reads through 55799 only, so another tag is refused there without the list too.
    try expectProfile(ProfileUnion, with_tagged, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectProfile(ProfileLabels, with_tagged, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A strict read has no tag at all.
    try expectProfile(Probe, zerde.cbor.ReadConfig{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} }, error.UnexpectedTag, &(.{0xa1} ++ text_55799 ++ .{0x00}));
}

/// One simple value of each kind, in the position of the value `x` of a `Probe`'s map.
const simple_of_kind = [_]struct { kind: zerde.cbor.SimpleKind, head: []const u8 }{
    .{ .kind = .boolean, .head = &.{0xf4} },
    .{ .kind = .boolean, .head = &.{0xf5} },
    .{ .kind = .null_value, .head = &.{0xf6} },
    .{ .kind = .undefined_value, .head = &.{0xf7} },
    .{ .kind = .unassigned, .head = &.{0xf0} },
    .{ .kind = .unassigned, .head = &.{ 0xf8, 0x20 } },
    .{ .kind = .unassigned, .head = &.{ 0xf8, 0xff } },
};

test "allowed_simple_values admits exactly the kinds it lists, and never refuses a float" {
    inline for (lenient_and_strict) |mode| {
        inline for (comptime std.enums.values(zerde.cbor.SimpleKind)) |listed| {
            const cfg: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &[_]zerde.cbor.SimpleKind{listed} };
            for (simple_of_kind) |case| {
                const expected: ?anyerror = if (case.kind == listed) null else error.UnexpectedToken;
                // A skipped value, a Raw item, inside an array, as a map key.
                var skipped: std.ArrayList(u8) = .empty;
                defer skipped.deinit(allocator);
                try skipped.appendSlice(allocator, &.{ 0xa1, 0x61, 'x' });
                try skipped.appendSlice(allocator, case.head);
                try expectProfile(Probe, cfg, expected, skipped.items);
                var raw: std.ArrayList(u8) = .empty;
                defer raw.deinit(allocator);
                try raw.appendSlice(allocator, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0x81 });
                try raw.appendSlice(allocator, case.head);
                try expectProfile(ProfileBoxed, cfg, expected, raw.items);
                var key: std.ArrayList(u8) = .empty;
                defer key.deinit(allocator);
                try key.append(allocator, 0xa1);
                try key.appendSlice(allocator, case.head);
                try key.append(allocator, 0x0a);
                try expectProfile(Probe, cfg, expected, key.items);
                // The pull reader has an event for false, true and null only, and refuses another simple value without the list too.
                const event = case.kind == listed and (listed == .boolean or listed == .null_value);
                try expectPullProfile(cfg, if (event) null else error.UnexpectedToken, case.head);
            }
            // Floats are not simple values, as a value or as a key.
            try expectProfile(Probe, cfg, null, &.{ 0xa1, 0x61, 'x', 0xf9, 0x3c, 0x00 });
            try expectProfile(Probe, cfg, null, &.{ 0xa1, 0xf9, 0x3c, 0x00, 0x0a });
        }
        // An empty list refuses every simple value and reads no float less.
        const none: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &.{} };
        try expectProfile(Probe, none, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf5 });
        try expectProfile(Probe, none, null, &.{ 0xa1, 0x61, 'x', 0xf9, 0x3e, 0x00 });
    }
}

test "a profile narrower than a stored-data profile refuses an integer key and a null where the wider one reads them" {
    // No tags, text keys, booleans only.
    inline for (lenient_and_strict) |mode| {
        const narrow: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_tags = &.{}, .allowed_key_kinds = &.{.text}, .allowed_simple_values = &.{.boolean} };
        const wide: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_tags = &.{}, .allowed_key_kinds = &.{ .unsigned, .negative, .text }, .allowed_simple_values = &.{ .boolean, .null_value } };
        const cases = [_]struct { input: []const u8, narrow: ?anyerror, wide: ?anyerror }{
            // A null in a skipped value, a Raw item, a nested array and a map value; an integer key in a skipped map.
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0x81, 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xa1, 0x61, 'y', 0xf6 }, .narrow = error.UnexpectedToken, .wide = null },
            .{ .input = &.{ 0xa1, 0x00, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            .{ .input = &.{ 0xa1, 0x20, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xa1, 0x01, 0x0a }, .narrow = error.UnexpectedType, .wide = null },
            // What both refuse, and what both read.
            .{ .input = &.{ 0xa1, 0x41, 0x61, 0x0a }, .narrow = error.UnexpectedType, .wide = error.UnexpectedType },
            .{ .input = &.{ 0xa1, 0xf4, 0x0a }, .narrow = error.UnexpectedType, .wide = error.UnexpectedType },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf7 }, .narrow = error.UnexpectedToken, .wide = error.UnexpectedToken },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf5 }, .narrow = null, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xf9, 0x3c, 0x00 }, .narrow = null, .wide = null },
            .{ .input = &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 }, .narrow = error.UnexpectedTag, .wide = error.UnexpectedTag },
        };
        for (cases) |case| {
            try expectProfile(Probe, narrow, case.narrow, case.input);
            try expectProfile(Probe, wide, case.wide, case.input);
        }
        // The same in a Raw item and a typed field.
        try expectProfile(ProfileBoxed, narrow, error.UnexpectedToken, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xf6 });
        try expectProfile(ProfileBoxed, wide, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xf6 });
        try expectProfile(ProfileBoxed, narrow, error.UnexpectedType, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileBoxed, wide, null, &.{ 0xa1, 0x63, 'r', 'a', 'w', 0xa1, 0x00, 0x0a });
        try expectProfile(ProfileNull, narrow, error.UnexpectedToken, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectProfile(ProfileNull, wide, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
        try expectPullProfile(narrow, error.UnexpectedToken, &.{ 0x81, 0xf6 });
        try expectPullProfile(wide, null, &.{ 0x81, 0xf6 });
        try expectPullProfile(narrow, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
        try expectPullProfile(wide, null, &.{ 0xa1, 0x00, 0x0a });
    }
}

test "the default config reads every key kind, simple value and tag that a read accepts without the lists" {
    for (key_of_kind) |case| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, 0xa1);
        try input.appendSlice(allocator, case.key);
        try input.append(allocator, 0x0a);
        try expectProfile(Probe, .{}, null, input.items);
    }
    for (simple_of_kind) |case| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.appendSlice(allocator, &.{ 0xa1, 0x61, 'x' });
        try input.appendSlice(allocator, case.head);
        try expectProfile(Probe, .{}, null, input.items);
    }
    try expectProfile(ProfileText, .{}, null, &.{ 0xa1, 0x61, 'a', 0xd9, 0xd9, 0xf7, 0x01 });
    try expectProfile(ProfileNull, .{}, null, &.{ 0xa1, 0x61, 'n', 0xf6 });
    try expectProfile(ProfileBool, .{}, null, &.{ 0xa1, 0x61, 'b', 0xf5 });
    // A config that states no list as `null`, which `expectProfile` cannot take.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 }, .{}, .{ .allowed_tags = null, .allowed_key_kinds = null, .allowed_simple_values = null });
    // And one whose lists are literals, of which every kind counts.
    _ = try zerde.cbor.parseSliceWith(Probe, allocator, &.{ 0xa1, 0x00, 0x00 }, .{}, .{ .allowed_key_kinds = &.{ .unsigned, .text } });
    // A `ReadConfig` with lists reads as an anonymous one does.
    const kinds: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{.text}, .allowed_simple_values = &[_]zerde.cbor.SimpleKind{.boolean} };
    try expectProfile(Probe, kinds, error.UnexpectedType, &.{ 0xa1, 0x00, 0x0a });
    try expectProfile(Probe, kinds, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf6 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x61, 'x', 0xf5 });
}

test "a read from a reader (the deserializer that owns its input) applies the three options too" {
    const text_only: zerde.cbor.ReadConfig = .{ .allowed_tags = &.{}, .allowed_key_kinds = &.{.text}, .allowed_simple_values = &.{.boolean} };
    const cases = [_]struct { input: []const u8, expected: ?anyerror }{
        .{ .input = &.{ 0xa1, 0x00, 0x01 }, .expected = error.UnexpectedType },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xf6 }, .expected = error.UnexpectedToken },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xc1, 0x00 }, .expected = error.UnexpectedTag },
        .{ .input = &.{ 0xa1, 0x61, 'x', 0xf5 }, .expected = null },
    };
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(case.input);
        const got = zerde.cbor.deserializeWith(Probe, allocator, &reader, .{}, text_only);
        if (case.expected) |err| {
            try std.testing.expectError(err, got);
        } else {
            _ = try got;
        }
    }
}

test "a bool or null field met an item of another type is a type error, whatever allowed_simple_values lists" {
    inline for (lenient_and_strict) |mode| {
        const nulls: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &.{.null_value} };
        const booleans: zerde.cbor.ReadConfig = .{ .mode = mode, .allowed_simple_values = &.{.boolean} };
        try expectProfile(ProfileBool, nulls, error.UnexpectedType, &.{ 0xa1, 0x61, 'b', 0x01 });
        try expectProfile(ProfileNull, booleans, error.UnexpectedType, &.{ 0xa1, 0x61, 'n', 0x61, 'x' });
        try expectProfile(ProfileBool, booleans, error.UnexpectedType, &.{ 0xa1, 0x61, 'b', 0xf9, 0x3c, 0x00 });
    }
    // The resumable read agrees on a tag in a key: a strict read has none, so it is a tag and not a key of a kind.
    const text_only: zerde.cbor.ReadConfig = .{ .mode = zerde.cbor.Mode.strict, .allowed_key_kinds = &.{.text} };
    try expectRefusedInChunks(ProfileText, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    try expectRefusedInChunks(ProfileLabels, .{}, text_only, error.UnexpectedTag, &.{ 0xa1, 0xc1, 0x61, 'a', 0x01 });
    // A list held in a `ReadConfig` (a slice) of several kinds admits each of them.
    const kinds: zerde.cbor.ReadConfig = .{ .allowed_key_kinds = &[_]zerde.cbor.MapKeyKind{ .text, .unsigned, .float } };
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x61, 'x', 0x00 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0x00, 0x00 });
    try expectProfile(Probe, kinds, null, &.{ 0xa1, 0xf9, 0x3c, 0x00, 0x00 });
    try expectProfile(Probe, kinds, error.UnexpectedType, &.{ 0xa1, 0x20, 0x00 });
    const simples: zerde.cbor.ReadConfig = .{ .allowed_simple_values = &[_]zerde.cbor.SimpleKind{ .boolean, .unassigned } };
    try expectProfile(Probe, simples, null, &.{ 0xa1, 0x61, 'x', 0xf5 });
    try expectProfile(Probe, simples, null, &.{ 0xa1, 0x61, 'x', 0xf0 });
    try expectProfile(Probe, simples, error.UnexpectedToken, &.{ 0xa1, 0x61, 'x', 0xf6 });
}

test "a ReadConfig written with list literals applies its lists" {
    const profile: zerde.cbor.ReadConfig = .{
        .allowed_tags = &.{},
        .allowed_key_kinds = &.{ .unsigned, .negative, .text },
        .allowed_simple_values = &.{ .boolean, .null_value },
    };
    try expectProfile(Probe, profile, null, &.{ 0xa1, 0x20, 0xf6 });
    try expectProfile(Probe, profile, error.UnexpectedTag, &.{ 0xa1, 0x20, 0xd9, 0xd9, 0xf7, 0x00 });
    try expectProfile(Probe, profile, error.UnexpectedType, &.{ 0xa1, 0x80, 0x00 });
    try expectProfile(Probe, profile, error.UnexpectedToken, &.{ 0xa1, 0x00, 0xf7 });
}
