//! The sizes of a wire read for a type that recurses through more than one list, against its largest values.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("wire_recursive_support.zig");
const allocator = std.testing.allocator;
const Two = support.Two;
const Three = support.Three;
const Optional = support.Optional;
const encoded = support.encoded;
const expectFits = support.expectFits;
const expectLargest = support.expectLargest;

test "a type that recurses through two members has sizes that its largest values fit" {
    try expectLargest(Two, 128, 100);
    try expectLargest(Two, 6, 100);
}

test "a type that recurses through three members has sizes that its largest values fit" {
    try expectLargest(Three, 128, 100);
    try expectLargest(Three, 6, 100);
}

test "a type that recurses through two optional lists has sizes that its largest values fit" {
    try expectLargest(Optional, 128, 100);
    try expectLargest(Optional, 6, 100);
}

test "a recursive type whose lists have a max_len of their own has sizes, though their product is past any integer" {
    const Capped = struct {
        l: []const @This(),
        r: []const @This(),
        pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .l = .{ .max_len = 4 }, .r = .{ .max_len = 4 } } };
    };
    const limits: zerde.Limits = .{ .max_items = 500 };
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    const arena = state.allocator();
    // A complete tree of two children in each list: 1 + 4 + 16 + 64 nodes, and one level of one child more below some.
    const full = struct {
        fn of(a: std.mem.Allocator, left: *usize, levels: usize) anyerror!Capped {
            var lists: [2]std.ArrayList(Capped) = .{ .empty, .empty };
            if (levels != 0) for (0..8) |at| {
                if (left.* == 0) break;
                left.* -= 1;
                try lists[at / 4].append(a, try of(a, left, levels - 1));
            };
            return .{ .l = lists[0].items, .r = lists[1].items };
        }
    };
    var left: usize = 99;
    const input = try encoded(arena, try full.of(arena, &left, 3));
    try expectFits(Capped, limits, input);
}
