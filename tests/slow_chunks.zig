//! The slow tests of reads in pieces. They have a file of their own because `zig build` runs files in parallel and the tests of one file in sequence.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("support.zig");
const allocator = std.testing.allocator;
const WireMsg = support.WireMsg;
const sampleMsg = support.sampleMsg;
const chunk_read = support.chunk_read;
const deterministicBytes = support.deterministicBytes;
const ChunkMeta = support.ChunkMeta;
const sampleChunkMeta = support.sampleChunkMeta;
const wholeOutcome = support.wholeOutcome;
const chunkedOutcome = support.chunkedOutcome;

const MutationTally = struct { reads: usize = 0, refused: usize = 0, key_shape: usize = 0 };

/// Every input that differs from `input` in one byte (set to each of `changes`) reads in pieces as it reads whole: the same
/// value or the same error, for the input cut at a few offsets. The one difference allowed is the documented one: a key of a
/// struct that is neither text nor an integer is refused as `UnknownField` where it is met (`typed_resume.zig`), where the
/// whole read reads the key first and so may find it malformed; those are counted in `key_shape`.
fn expectSameOnMutations(comptime T: type, comptime serde_cfg: anytype, comptime read_cfg: anytype, input: []const u8) !MutationTally {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mutable = try allocator.dupe(u8, input);
    defer allocator.free(mutable);
    var tally: MutationTally = .{};
    const changes = [_]u8{ 0x00, 0x01, 0x18, 0x1f, 0x20, 0x61, 0x7f, 0x80, 0xa0, 0xc0, 0xf4, 0xf6, 0xf9, 0xff };
    for (0..input.len) |at| {
        for (changes) |change| {
            if (change == input[at]) continue;
            mutable[at] = change;
            defer mutable[at] = input[at];
            _ = arena_state.reset(.retain_capacity);
            const whole = wholeOutcome(T, serde_cfg, read_cfg, arena, mutable);
            if (whole == .err) tally.refused += 1;
            // Cuts at a few offsets around the changed byte and at both ends.
            for ([_]usize{ 0, 1, at, at + 1, mutable.len / 2, mutable.len }) |cut| {
                if (cut > mutable.len) continue;
                tally.reads += 1;
                const got = chunkedOutcome(T, serde_cfg, read_cfg, arena, mutable, &.{cut});
                switch (whole) {
                    .value => |value| {
                        if (got != .value) {
                            std.debug.print("byte {d} to {x:0>2}, cut {d}: whole read a value, chunks gave {s}\n", .{ at, change, cut, @errorName(got.err) });
                            return error.TestUnexpectedResult;
                        }
                        try std.testing.expectEqualDeep(value, got.value);
                    },
                    .err => |err| {
                        if (got == .err and got.err == err) continue;
                        if (got == .err and got.err == error.UnknownField) {
                            tally.key_shape += 1;
                            continue;
                        }
                        std.debug.print("byte {d} to {x:0>2}, cut {d}: whole gave {s}, chunks gave {s}\n{x}\n", .{ at, change, cut, @errorName(err), if (got == .err) @errorName(got.err) else "a value", mutable });
                        return error.TestUnexpectedResult;
                    },
                }
            }
        }
    }
    return tally;
}

test "mutated inputs read in pieces as they read whole: the same value, or the same error" {
    const msg = try deterministicBytes(WireMsg, .{}, sampleMsg());
    defer allocator.free(msg);
    const msg_tally = try expectSameOnMutations(WireMsg, .{}, chunk_read, msg);
    try std.testing.expect(msg_tally.refused > msg.len);
    try std.testing.expect(msg_tally.key_shape * 20 < msg_tally.reads);
    const meta = try deterministicBytes(ChunkMeta, .{}, sampleChunkMeta());
    defer allocator.free(meta);
    const meta_tally = try expectSameOnMutations(ChunkMeta, .{}, chunk_read, meta);
    try std.testing.expect(meta_tally.refused > meta.len);
    try std.testing.expect(meta_tally.key_shape * 20 < meta_tally.reads);
}
