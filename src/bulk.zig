//! Scans over runs of bytes for the string paths of the JSON, CBOR, TOML, YAML and ZON backends.
//!
//! The word versions use 64-bit integer operations only, so they behave the same on every target and
//! need no SIMD: a WebAssembly build without `simd128` gets their speedup. Where the target has
//! vectors (`std.simd.suggestVectorLength`: a native target, or WebAssembly with `simd128`) the scan for
//! the end of a string uses them instead. Each function has an obvious byte-wise reference in the
//! tests, which it must match on every input.

const std = @import("std");
const builtin = @import("builtin");

const ones: u64 = 0x0101010101010101;
const highs: u64 = 0x8080808080808080;

/// Whether any byte of `word` is zero (exact as a yes or no, though not as a position).
fn hasZero(word: u64) bool {
    return ((word -% ones) & ~word & highs) != 0;
}

/// Whether any byte of `word` is below `limit` (at most 128; exact as a yes or no).
fn hasBelow(word: u64, comptime limit: u8) bool {
    return ((word -% ones * limit) & ~word & highs) != 0;
}

/// The index of the first byte of `bytes` at or after `from` that a JSON string cannot hold as it
/// is: `"`, `\` or a control character below 0x20. `bytes.len` when there is none. It looks at a
/// vector of bytes at a time where the target has vectors, and a word at a time elsewhere.
pub fn findStringSpecial(bytes: []const u8, from: usize) usize {
    return findStop(.string, bytes, from);
}

/// `findStringSpecial` with the stops of another kind of string.
pub fn findStop(comptime stops: Stops, bytes: []const u8, from: usize) usize {
    var unused = false;
    return findSpecial(false, stops, bytes, from, &unused);
}

/// Which bytes a scan stops at. Each kind stops at `"`, `\` and the bytes below 0x20.
pub const Stops = enum {
    /// A JSON string.
    string,
    /// A ZON literal, which also escapes 0x7f and decodes what is not ASCII: 0x7f and all above.
    literal,
    /// A TOML basic string, which also escapes 0x7f.
    toml,
    /// A YAML double-quoted scalar, which also escapes 0x7f and some code points whose UTF-8 starts 0xc2, 0xe2 or 0xef.
    yaml,
    /// What a YAML plain scalar cannot hold without a look: the stops of `yaml` and `,`, `[`, `]`, `{`, `}`, `#` and `:`.
    yaml_plain,

    /// The single bytes a kind stops at beside the common ones.
    fn more(comptime stops: Stops) []const u8 {
        return switch (stops) {
            .string, .literal => "",
            .toml => "\x7f",
            .yaml => "\x7f\xc2\xe2\xef",
            .yaml_plain => "\x7f\xc2\xe2\xef,[]{}#:",
        };
    }

    /// Whether a scan of this kind stops at `c`.
    inline fn at(comptime stops: Stops, c: u8) bool {
        if (c == '"' or c == '\\' or c < 0x20) return true;
        if (stops == .literal) return c >= 0x7f;
        inline for (comptime stops.more()) |byte| if (c == byte) return true;
        return false;
    }
};

/// `findStringSpecial` that also sets `high` when a byte from `from` to the one it returns is 0x80 or above: a run
/// with none is ASCII, which needs no UTF-8 check. It may set `high` for a byte a little past the one it returns,
/// which costs a check that was not needed and never skips one that was.
pub fn findStringSpecialNotingHigh(bytes: []const u8, from: usize, high: *bool) usize {
    return findSpecial(true, .string, bytes, from, high);
}

fn findSpecial(comptime note_high: bool, comptime stops: Stops, bytes: []const u8, from: usize, high: *bool) usize {
    if (comptime std.simd.suggestVectorLength(u8)) |width| {
        if (width > short_width) return findStringSpecialTwoStage(width, note_high, stops, bytes, from, high);
        return findStringSpecialVector(width, note_high, stops, bytes, from, high);
    }
    return findStringSpecialWords(note_high, stops, bytes, from, high);
}

/// The width of the first steps of `findStringSpecialTwoStage`.
const short_width = 32;

/// `findStringSpecialVector` for a target whose vectors are wider than `short_width` (AVX-512 on AMD Zen 4 and Zen 5):
/// two steps of `short_width` bytes, then `width` bytes at a time. Most strings a parser scans end within those first
/// steps, and the reader waits on where each one ends; there a 64-byte step costs more than a 32-byte one (a large JSON
/// parse measured 116.4 to 117.6 ms with 64-byte steps against 109.7 to 112.6 ms like this). A limit of 32 or
/// 16 bytes throughout is as fast there and takes 2 to 4 times as long on long ASCII text. The
/// wide loop is called, not inlined, so the code inlined into each caller stays the size of the short steps; inlining
/// it made the same parse 124 ms.
fn findStringSpecialTwoStage(comptime width: usize, comptime note_high: bool, comptime stops: Stops, bytes: []const u8, from: usize, high: *bool) usize {
    var i = from;
    inline for (0..2) |_| {
        if (i + short_width > bytes.len) return findSpecialBytes(note_high, stops, bytes, i, high);
        if (vectorStep(short_width, note_high, stops, bytes, i, high)) |at| return at;
        i += short_width;
    }
    return @call(.never_inline, findStringSpecialVector, .{ width, note_high, stops, bytes, i, high });
}

/// `findStringSpecial` with vectors of `width` bytes; with `note_high`, `findStringSpecialNotingHigh`.
pub fn findStringSpecialVector(comptime width: usize, comptime note_high: bool, comptime stops: Stops, bytes: []const u8, from: usize, high: *bool) usize {
    var i = from;
    while (i + width <= bytes.len) : (i += width) {
        if (vectorStep(width, note_high, stops, bytes, i, high)) |at| return at;
    }
    return findSpecialBytes(note_high, stops, bytes, i, high);
}

/// The stops of a kind in a text, one after another, for a writer that asks for the next one each time. Stops that are
/// close together cost one look at their chunk: the chunk that held the last one is kept with the places of its stops.
pub fn Finder(comptime stops: Stops) type {
    return struct {
        const Self = @This();
        /// Where the chunk that is kept ends; zero before there is one.
        end: usize = 0,
        /// The stops of that chunk, its first byte lowest.
        mask: u32 = 0,

        /// `findStop` of `bytes` from `from`, which no earlier call was above. `bytes` is the same text in each call,
        /// or a shorter start of it.
        pub inline fn next(self: *Self, bytes: []const u8, from: usize) usize {
            // A text shorter than a chunk has none to keep, and its caller pays a compare for that and no call.
            if (comptime std.simd.suggestVectorLength(u8) == null or builtin.cpu.arch.endian() != .little) return findStop(stops, bytes, from);
            if (bytes.len < short_width) return findStop(stops, bytes, from);
            return self.nextKept(bytes, from);
        }

        fn nextKept(self: *Self, bytes: []const u8, from: usize) usize {
            var at = from;
            if (at < self.end) {
                const rest = self.mask >> @intCast(short_width - (self.end - at));
                if (rest != 0) return @min(at + @ctz(rest), bytes.len);
                at = self.end;
                if (at >= bytes.len) return bytes.len;
            }
            if (at + short_width <= bytes.len) {
                self.end = at + short_width;
                self.mask = @bitCast(stopsIn(short_width, stops, bytes[at..][0..short_width].*));
                if (self.mask != 0) return at + @ctz(self.mask);
                at += short_width;
            }
            return findStop(stops, bytes, at);
        }
    };
}

/// Which of the bytes of `chunk` a scan of a kind stops at.
inline fn stopsIn(comptime width: usize, comptime stops: Stops, chunk: @Vector(width, u8)) @Vector(width, bool) {
    const Vector = @Vector(width, u8);
    var stop = (chunk == @as(Vector, @splat('"'))) | (chunk == @as(Vector, @splat('\\'))) | (chunk < @as(Vector, @splat(0x20)));
    if (stops == .literal) stop |= chunk >= @as(Vector, @splat(0x7f));
    inline for (comptime stops.more()) |byte| stop |= chunk == @as(Vector, @splat(byte));
    return stop;
}

/// The index of the first special byte in the `width` bytes at `i`, if there is one; with `note_high`, sets `high` when
/// one of them is 0x80 or above.
inline fn vectorStep(comptime width: usize, comptime note_high: bool, comptime stops: Stops, bytes: []const u8, i: usize, high: *bool) ?usize {
    const Vector = @Vector(width, u8);
    const chunk: Vector = bytes[i..][0..width].*;
    if (note_high and @reduce(.Or, chunk >= @as(Vector, @splat(0x80)))) high.* = true;
    const stop = stopsIn(width, stops, chunk);
    if (comptime builtin.cpu.arch.endian() == .little) {
        // The lanes as the bits of one integer, the first lane lowest: `std.simd.firstTrue` takes a horizontal
        // minimum instead, which at 64 lanes (AVX-512) costs more than the scan.
        const mask: @Int(.unsigned, width) = @bitCast(stop);
        if (mask != 0) return i + @ctz(mask);
    } else if (std.simd.firstTrue(stop)) |offset| return i + offset;
    return null;
}

/// `findStringSpecial` a word at a time, for a target without vectors; with `note_high`, `findStringSpecialNotingHigh`.
pub fn findStringSpecialWords(comptime note_high: bool, comptime stops: Stops, bytes: []const u8, from: usize, high: *bool) usize {
    var i = from;
    while (i + 8 <= bytes.len) : (i += 8) {
        const word = std.mem.readInt(u64, bytes[i..][0..8], .little);
        if (hasZero(word ^ (ones * '"')) or hasZero(word ^ (ones * '\\')) or hasBelow(word, 0x20)) break;
        // A byte of 0x7f or above has its high bit set, or gets it from the one added.
        if (stops == .literal and (word | (word +% ones)) & highs != 0) break;
        var more = false;
        inline for (comptime stops.more()) |byte| more = more or hasZero(word ^ (ones * byte));
        if (more) break;
        if (note_high and word & highs != 0) high.* = true;
    }
    return findSpecialBytes(note_high, stops, bytes, i, high);
}

/// Whether a scan of a kind stops at each byte.
fn StopTable(comptime stops: Stops) type {
    return struct {
        const at: [256]bool = blk: {
            @setEvalBranchQuota(10_000);
            var table: [256]bool = undefined;
            for (&table, 0..) |*stop, byte| stop.* = stops.at(byte);
            break :blk table;
        };
    };
}

/// The scan a byte at a time, for what is left after the wide steps.
fn findSpecialBytes(comptime note_high: bool, comptime stops: Stops, bytes: []const u8, from: usize, high: *bool) usize {
    var i = from;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (note_high and c >= 0x80) high.* = true;
        if (StopTable(stops).at[c]) return i;
    }
    return bytes.len;
}

/// Whether `bytes` is valid UTF-8. Where the standard library skips ASCII in vector chunks (a native
/// target, or WebAssembly with `simd128`) its validator is already as fast as `validUtf8Words`, so it
/// is used; elsewhere, which includes a WebAssembly build without SIMD, the word-at-a-time one is.
pub fn validUtf8(bytes: []const u8) bool {
    if (comptime std.simd.suggestVectorLength(u8) != null) return isShortAscii(bytes) or std.unicode.utf8ValidateSlice(bytes);
    return validUtf8Words(bytes);
}

/// Whether `bytes` is ASCII of at most 32 bytes. Most text in a document is, and the standard library checks what is shorter than
/// a vector a byte at a time. The last word overlaps the one before it, so no byte is read alone from eight bytes up.
inline fn isShortAscii(bytes: []const u8) bool {
    if (bytes.len > 32) return false;
    var seen: u64 = 0;
    if (bytes.len >= 8) {
        var i: usize = 0;
        while (i + 8 < bytes.len) : (i += 8) seen |= std.mem.readInt(u64, bytes[i..][0..8], .little);
        seen |= std.mem.readInt(u64, bytes[bytes.len - 8 ..][0..8], .little);
    } else if (bytes.len >= 4) {
        seen = std.mem.readInt(u32, bytes[0..4], .little) | std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    } else {
        for (bytes) |byte| seen |= byte;
    }
    return seen & highs == 0;
}

/// UTF-8 checked a piece at a time, as a stream delivers it: `feed` says whether a piece is valid after what came before,
/// and keeps the bytes of a sequence the piece ends inside (at most three) for the next; `done` says that none is left
/// unfinished. What it accepts is what `validUtf8` accepts of the pieces joined.
pub const Utf8Stream = struct {
    tail: [4]u8 = undefined,
    len: usize = 0,

    pub fn feed(self: *Utf8Stream, piece: []const u8) bool {
        var rest = piece;
        if (self.len != 0) {
            const need = std.unicode.utf8ByteSequenceLength(self.tail[0]) catch return false;
            const take = @min(need - self.len, rest.len);
            @memcpy(self.tail[self.len..][0..take], rest[0..take]);
            self.len += take;
            rest = rest[take..];
            if (self.len < need) return true;
            if (!std.unicode.utf8ValidateSlice(self.tail[0..need])) return false;
            self.len = 0;
        }
        // An incomplete sequence at the end waits for the next piece.
        var end = rest.len;
        var back: usize = 0;
        while (back < 3 and back < rest.len) : (back += 1) {
            const byte = rest[rest.len - 1 - back];
            if (byte & 0xc0 == 0x80) continue;
            const need = std.unicode.utf8ByteSequenceLength(byte) catch break;
            if (need > back + 1) end = rest.len - 1 - back;
            break;
        }
        if (!validUtf8(rest[0..end])) return false;
        self.len = rest.len - end;
        @memcpy(self.tail[0..self.len], rest[end..]);
        return true;
    }

    pub fn done(self: Utf8Stream) bool {
        return self.len == 0;
    }
};

/// Whether `bytes` is valid UTF-8, skipping ASCII eight bytes at a time. Text that is not ASCII is
/// checked by the standard library's decoder, a region at a time: from the first byte of a word with
/// a high bit to the end of the run of such words.
pub fn validUtf8Words(bytes: []const u8) bool {
    var i: usize = 0;
    while (true) {
        while (i + 8 <= bytes.len and (std.mem.readInt(u64, bytes[i..][0..8], .little) & highs) == 0) i += 8;
        // A word that holds a high byte starts here, so the byte is within seven.
        while (i < bytes.len and bytes[i] < 0x80) i += 1;
        if (i >= bytes.len) return true;

        // From here to the end of the run of words that hold a high byte. The word after it has none, so no
        // sequence runs on into it; fewer than eight bytes left are part of the region, whole.
        var end = i + 1;
        while (end + 8 <= bytes.len and (std.mem.readInt(u64, bytes[end..][0..8], .little) & highs) != 0) end += 8;
        if (end + 8 > bytes.len) end = bytes.len;
        if (!std.unicode.utf8ValidateSlice(bytes[i..end])) return false;
        i = end;
    }
}

/// `writeAll` of a text that is known when the code is compiled: with room it is a store, where `writeAll` calls
/// `memcpy` for it.
pub inline fn writeConstant(writer: *std.Io.Writer, comptime text: []const u8) std.Io.Writer.Error!void {
    if (writer.buffer.len - writer.end < text.len) return writer.writeAll(text);
    writer.buffer[writer.end..][0..text.len].* = text[0..text.len].*;
    writer.end += text.len;
}

/// `true` or `false`, as every text format spells a bool.
pub inline fn writeBool(writer: *std.Io.Writer, value: bool) std.Io.Writer.Error!void {
    if (value) try writeConstant(writer, "true") else try writeConstant(writer, "false");
}

/// `writeAll` of a run between two escapes, which is often a byte or two: with room it is copied here, where
/// `writeAll` calls `memcpy`.
pub inline fn writeRun(writer: *std.Io.Writer, run: []const u8) std.Io.Writer.Error!void {
    if (writer.buffer.len - writer.end < run.len) return writer.writeAll(run);
    for (writer.buffer[writer.end..][0..run.len], run) |*to, from| to.* = from;
    writer.end += run.len;
}

/// The strings that `writeEscaped` and `escapeSome` spell, which `escapeInto` has every escape of.
pub const Escapes = enum {
    /// A JSON string.
    json,
    /// A TOML basic string, which escapes what a JSON string does and 0x7f.
    toml,

    fn stops(comptime escapes: Escapes) Stops {
        return switch (escapes) {
            .json => .string,
            .toml => .toml,
        };
    }
};

/// Writes `bytes` as the characters of a JSON string or of a TOML basic string (no quotes): runs that need no escape
/// go out as they are, and the rest as `\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t` or `\u00xx`, which TOML also writes for
/// 0x7f. For JSON the output is what `std.json.Stringify.encodeJsonStringChars` writes. The text goes straight into
/// the writer's spare buffer (`escapeSome`). The first run, and what finds less than six bytes of room there, goes
/// through `writeAll`, which drains the writer.
pub fn writeEscaped(comptime escapes: Escapes, writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    const stops = comptime escapes.stops();
    // Most text needs no escape: it is one run, and `writeAll` takes it with no step of the loop.
    var at = findStop(stops, bytes, 0);
    try writer.writeAll(bytes[0..at]);
    while (at < bytes.len) {
        escapeSome(escapes, writer, bytes, &at);
        if (at == bytes.len) return;
        // Less than six bytes of room: the next run or escape goes through `writeAll`.
        const special = findStop(stops, bytes, at);
        if (special > at) {
            try writer.writeAll(bytes[at..special]);
            at = special;
        } else {
            var escape: [6]u8 = undefined;
            try writer.writeAll(escape[0..escapeInto(&escape, bytes[at])]);
            at += 1;
        }
    }
}

/// Puts `value` from `at.*` into the spare buffer of `w` as `writeEscaped` spells it, without draining `w`: it
/// takes a step only while six bytes are left, which hold any escape. A step is the plain bytes up to the next
/// special one, cut where the buffer ends, and that byte's escape. It moves `at` past what went in. A whole write
/// and a write in windows both put text out through this.
pub fn escapeSome(comptime escapes: Escapes, w: *std.Io.Writer, value: []const u8, at: *usize) void {
    const stops = comptime escapes.stops();
    var finder: Finder(stops) = .{};
    while (at.* < value.len) {
        const room = w.buffer.len - w.end;
        if (room < 6) return;
        // The scan stops where the buffer does, so a window costs its own size.
        const scanned = @min(value.len, at.* + room);
        // A JSON write mostly has long plain runs, and the chunk that `Finder` keeps costs more there than it saves.
        const special = if (escapes == .json) findStop(stops, value[0..scanned], at.*) else finder.next(value[0..scanned], at.*);
        if (special > at.*) {
            @memcpy(w.buffer[w.end..][0 .. special - at.*], value[at.*..special]);
            w.end += special - at.*;
            at.* = special;
            if (special == scanned or w.buffer.len - w.end < 6) continue;
        }
        w.end += escapeInto(w.buffer[w.end..][0..6], value[at.*]);
        at.* += 1;
    }
}

/// The escape of byte `c` (a `"`, a `\`, a control character or 0x7f) as the characters of a JSON string,
/// written to the start of `out`; how many bytes it is.
pub fn escapeInto(out: *[6]u8, c: u8) usize {
    const hex = "0123456789abcdef";
    out[0] = '\\';
    switch (c) {
        '"' => out[1] = '"',
        '\\' => out[1] = '\\',
        0x08 => out[1] = 'b',
        0x0c => out[1] = 'f',
        '\n' => out[1] = 'n',
        '\r' => out[1] = 'r',
        '\t' => out[1] = 't',
        else => {
            out[1] = 'u';
            out[2] = '0';
            out[3] = '0';
            out[4] = hex[c >> 4];
            out[5] = hex[c & 0xf];
            return 6;
        },
    }
    return 2;
}

fn referenceSpecial(comptime stops: Stops, bytes: []const u8, from: usize) usize {
    const also = switch (stops) {
        .string, .literal => "",
        .toml => "\x7f",
        .yaml => "\x7f\xc2\xe2\xef",
        .yaml_plain => "\x7f\xc2\xe2\xef,[]{}#:",
    };
    for (bytes[from..], from..) |c, i| {
        if (c == '"' or c == '\\' or c < 0x20 or (stops == .literal and c >= 0x7f) or std.mem.indexOfScalar(u8, also, c) != null) return i;
    }
    return bytes.len;
}

/// Checks one scan: it finds what the byte-wise reference finds, and with `notes_high` it notes every byte of 0x80 or
/// above before that one and notes nothing in text that has none.
fn expectFind(comptime find: anytype, comptime notes_high: bool, bytes: []const u8, from: usize) !void {
    var high = false;
    const at = find(bytes, from, &high);
    try std.testing.expectEqual(referenceSpecial(.string, bytes, from), at);
    if (!notes_high) return;
    for (bytes[from..at]) |c| if (c >= 0x80) try std.testing.expect(high);
    for (bytes[from..]) |c| {
        if (c >= 0x80) break;
    } else try std.testing.expect(!high);
}

fn expectFinder(comptime find: anytype, comptime notes_high: bool, comptime len: usize) !void {
    // Every special byte at every offset of a buffer long enough for several words and vectors, with
    // plain bytes (ASCII and not) around it.
    var buffer: [len]u8 = undefined;
    for ([_]u8{ 'a', 0x7f, 0x80, 0xff, 0x20 }) |filler| {
        @memset(&buffer, filler);
        for (0..buffer.len) |position| {
            for ([_]u8{ '"', '\\', 0x00, 0x1f, 0x0a }) |special| {
                buffer[position] = special;
                for (0..buffer.len + 1) |from| try expectFind(find, notes_high, &buffer, from);
                buffer[position] = filler;
            }
        }
        for (0..buffer.len + 1) |from| try expectFind(find, notes_high, &buffer, from);
    }
    // One high byte in ASCII, before a special and after it, at every offset.
    @memset(&buffer, 'a');
    buffer[40] = '"';
    for (0..buffer.len) |position| {
        if (position == 40) continue;
        buffer[position] = 0xc3;
        for (0..buffer.len + 1) |from| try expectFind(find, notes_high, &buffer, from);
        buffer[position] = 'a';
    }
    // Bytes next to the special ones are not mistaken for them: `#` is `"` plus one, `]` is `\` plus one.
    const near = "!#$[]^ ~\x7f\x80\xa2\xdc\xdd\xde";
    try expectFind(find, notes_high, near ++ near ++ near, 0);
    var many: [64]u8 = undefined;
    for (&many, 0..) |*c, i| c.* = near[i % near.len];
    try expectFind(find, notes_high, &many, 0);
}

/// One way of scanning, as a function of the bytes, the start and the note.
fn Scan(comptime width: ?usize, comptime note_high: bool) type {
    return struct {
        fn find(bytes: []const u8, from: usize, high: *bool) usize {
            if (width) |w| return findStringSpecialVector(w, note_high, .string, bytes, from, high);
            return findStringSpecialWords(note_high, .string, bytes, from, high);
        }
    };
}

/// The two-stage scan with a wide step of `width` bytes, which any target can run, whatever its own vectors are.
fn TwoStage(comptime width: usize, comptime note_high: bool) type {
    return struct {
        fn find(bytes: []const u8, from: usize, high: *bool) usize {
            return findStringSpecialTwoStage(width, note_high, .string, bytes, from, high);
        }
    };
}

fn plainFind(bytes: []const u8, from: usize, high: *bool) usize {
    _ = high;
    return findStringSpecial(bytes, from);
}

/// Long enough to reach the two-stage scan's wide loop after its two short steps, and the bytes after that loop.
const two_stage_len = 2 * short_width + 64 + 22;

test "findStringSpecial matches the byte-wise scan at every position and length, whichever way it scans" {
    try expectFinder(plainFind, false, 71);
    try expectFinder(Scan(null, false).find, false, 71);
    try expectFinder(Scan(8, false).find, false, 71);
    try expectFinder(Scan(16, false).find, false, 71);
    try expectFinder(Scan(32, false).find, false, 71);
    try expectFinder(TwoStage(64, false).find, false, two_stage_len);
}

test "findStop matches the byte-wise scan for each kind of string and every byte at every position, whichever way it scans" {
    var buffer: [two_stage_len]u8 = @splat('a');
    var unused = false;
    for (0..256) |byte| {
        for ([_]usize{ 0, 1, 7, 8, 15, 31, 33, 63, 65, 130, buffer.len - 1 }) |position| {
            buffer[position] = @intCast(byte);
            defer buffer[position] = 'a';
            for ([_]usize{ 0, 1, position, position + 1 }) |from| {
                inline for (std.enums.values(Stops)) |stops| {
                    const expected = referenceSpecial(stops, &buffer, from);
                    try std.testing.expectEqual(expected, findStop(stops, &buffer, from));
                    try std.testing.expectEqual(expected, findStringSpecialWords(false, stops, &buffer, from, &unused));
                    try std.testing.expectEqual(expected, findStringSpecialVector(16, false, stops, &buffer, from, &unused));
                    try std.testing.expectEqual(expected, findStringSpecialTwoStage(64, false, stops, &buffer, from, &unused));
                }
            }
        }
    }
}

test "findStringSpecialNotingHigh notes each byte of 0x80 or above before the one it finds, whichever way it scans" {
    try expectFinder(findStringSpecialNotingHigh, true, 71);
    try expectFinder(Scan(null, true).find, true, 71);
    try expectFinder(Scan(16, true).find, true, 71);
    try expectFinder(Scan(64, true).find, true, 71);
    try expectFinder(TwoStage(64, true).find, true, two_stage_len);
}

test "validUtf8 sees a byte that is not ASCII at each place of a text of each length" {
    var text: [70]u8 = @splat('a');
    for (0..text.len + 1) |len| {
        try std.testing.expect(validUtf8(text[0..len]));
        for (0..len) |at| {
            text[at] = 0x80;
            defer text[at] = 'a';
            try std.testing.expect(!validUtf8(text[0..len]));
        }
    }
}

test "validUtf8 and validUtf8Words agree with the standard library on valid and invalid input" {
    const valid = [_][]const u8{
        "",             "a",                 "plain ascii text that is longer than a word",
        "h\xc3\xa9llo", "\xe2\x82\xac euro", "\xf0\x9f\x98\x80 grin",
        "\x7f\x00\x01", "\xc2\x80",          "\xdf\xbf",
        "\xe0\xa0\x80", "\xed\x9f\xbf",      "\xee\x80\x80",
        "\xef\xbf\xbf", "\xf0\x90\x80\x80",  "\xf4\x8f\xbf\xbf",
    };
    for (valid) |text| {
        try std.testing.expect(validUtf8(text));
        try std.testing.expect(validUtf8Words(text));
    }
    const invalid = [_][]const u8{
        "\x80",             "\xbf",                     "\xc0\x80",
        "\xc1\xbf",         "\xc2",                     "\xc2\x20",
        "\xe0\x80\x80",     "\xe0\x9f\xbf",             "\xed\xa0\x80",
        "\xed\xbf\xbf",     "\xe2\x82",                 "\xf0\x80\x80\x80",
        "\xf0\x8f\xbf\xbf", "\xf4\x90\x80\x80",         "\xf5\x80\x80\x80",
        "\xff",             "\xfe",                     "abcdefgh\xc3",
        "abcdefgh\x80",     "abcdefghijklmnop\xe2\x82",
    };
    for (invalid) |text| {
        try std.testing.expect(!validUtf8(text));
        try std.testing.expect(!validUtf8Words(text));
    }
    // Every one- to three-byte prefix pattern, against the standard library: no disagreement.
    var buffer: [3]u8 = undefined;
    var a: usize = 0;
    while (a < 256) : (a += 1) {
        buffer[0] = @intCast(a);
        try std.testing.expectEqual(std.unicode.utf8ValidateSlice(buffer[0..1]), validUtf8Words(buffer[0..1]));
        var b: usize = 0;
        while (b < 256) : (b += 1) {
            buffer[1] = @intCast(b);
            try std.testing.expectEqual(std.unicode.utf8ValidateSlice(buffer[0..2]), validUtf8Words(buffer[0..2]));
            var c: usize = 0;
            while (c < 256) : (c += 16) {
                buffer[2] = @intCast(c);
                try std.testing.expectEqual(std.unicode.utf8ValidateSlice(buffer[0..3]), validUtf8Words(buffer[0..3]));
            }
        }
    }
    // A valid sequence that straddles the end of a word, and an invalid byte in a later word.
    var padded: [40]u8 = @splat('x');
    @memcpy(padded[7..9], "\xc3\xa9");
    try std.testing.expect(validUtf8Words(&padded));
    padded[30] = 0xff;
    try std.testing.expect(!validUtf8Words(&padded));
    // Every position of a two- and a three-byte character in a longer ASCII text, valid and cut short.
    var text: [41]u8 = @splat('x');
    for (0..text.len - 2) |position| {
        @memset(&text, 'x');
        @memcpy(text[position..][0..3], "\xe2\x82\xac");
        try std.testing.expect(validUtf8Words(&text));
        text[position + 2] = 'x';
        try std.testing.expect(!validUtf8Words(&text));
        text[position + 2] = 0xac;
        text[position + 1] = 'x';
        try std.testing.expect(!validUtf8Words(&text));
    }
    // Several non-ASCII words in a row, the last character ending just past a word.
    const run = "\xe2\x82\xac\xe2\x82\xac\xe2\x82\xac\xe2\x82\xac\xe2\x82\xac\xe2\x82\xac\xe2\x82\xac\xe2\x82\xactail";
    try std.testing.expect(validUtf8Words(run));
    try std.testing.expect(!validUtf8Words(run[0 .. run.len - 6]));
}

test "escapeSome puts out a text in windows of every size as writeEscaped writes it" {
    // Escapes that take six bytes fill a window faster than its chunk is used up, so the next stop of the chunk lies past
    // what the window has room for.
    const texts = [_][]const u8{
        "\x01\x01\x01\x01\x01aaaaaaaaaaaaaaaaaaaaaaaa\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        // The same after a run longer than a chunk, so that the window ends behind the text that a chunk is kept of.
        "pppppppppppppppppppppppppppppppppppppppp\x01\x01\x01\x01\x01aaaaaaaaaaaaaaaaaaaaaaaa\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a\"a plain text to the end of it",
    };
    // A TOML write keeps a chunk's stops between windows' steps and a JSON write scans for each.
    inline for (.{ Escapes.json, Escapes.toml }) |escapes| for (texts) |text| {
        var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer whole.deinit();
        try writeEscaped(escapes, &whole.writer, text);
        var window: [100]u8 = undefined;
        for (6..window.len) |size| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(std.testing.allocator);
            var at: usize = 0;
            while (at < text.len) {
                var writer = std.Io.Writer.fixed(window[0..size]);
                escapeSome(escapes, &writer, text, &at);
                try out.appendSlice(std.testing.allocator, writer.buffered());
            }
            try std.testing.expectEqualStrings(whole.written(), out.items);
        }
    };
}

test "writeEscaped writes what the standard library writes" {
    // Every single byte that is valid UTF-8 on its own (ASCII), and the multi-byte text around them.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    var byte: u8 = 0;
    while (byte < 0x80) : (byte += 1) {
        out.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        const text = [_]u8{ 'a', byte, 'b' };
        try writeEscaped(.json, &out.writer, &text);
        try std.json.Stringify.encodeJsonStringChars(&text, .{}, &expected.writer);
        try std.testing.expectEqualStrings(expected.written(), out.written());
    }
    // A long string with specials at several places, a run of them, and non-ASCII text.
    const text = "A \"quoted\" word, a back\\slash,\nnew line\ttab\x01\x1f\x7f and h\xc3\xa9llo \xe2\x82\xac, then plain text for a while ......................\"\"\"\\\\\n\n";
    out.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    try writeEscaped(.json, &out.writer, text);
    try std.json.Stringify.encodeJsonStringChars(text, .{}, &expected.writer);
    try std.testing.expectEqualStrings(expected.written(), out.written());
    // And empty.
    out.clearRetainingCapacity();
    try writeEscaped(.json, &out.writer, "");
    try std.testing.expectEqualStrings("", out.written());
}

test "writeEscaped fills the spare room of the writer exactly, and falls back when an escape does not fit" {
    const text = "\"\\\n\x01 plain \t\"\x1f\r\"";
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    try std.json.Stringify.encodeJsonStringChars(text, .{}, &expected.writer);
    // A buffer of exactly the output: the last escapes do not have six bytes of room and must not overrun.
    var exact: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(exact[0..expected.written().len]);
    try writeEscaped(.json, &writer, text);
    try std.testing.expectEqualStrings(expected.written(), writer.buffered());
    // One byte less is an error, not a write past the buffer.
    var short = std.Io.Writer.fixed(exact[0 .. expected.written().len - 1]);
    try std.testing.expectError(error.WriteFailed, writeEscaped(.json, &short, text));
    // A buffer too small to hold an escape at all drains as it goes.
    var sink: [3]u8 = undefined;
    var counting = std.Io.Writer.Discarding.init(&sink);
    try writeEscaped(.json, &counting.writer, text);
    try std.testing.expectEqual(@as(u64, expected.written().len), counting.fullCount() + counting.writer.end);
    // Output already in the buffer is kept in front of the escape.
    var prefixed: [64]u8 = undefined;
    var after = std.Io.Writer.fixed(&prefixed);
    try after.writeAll("pre:");
    try writeEscaped(.json, &after, "\"x\n");
    try std.testing.expectEqualStrings("pre:\\\"x\\n", after.buffered());
}

/// Whether the pieces, fed one after another, are valid UTF-8 as a whole: what `validUtf8` says of them joined.
fn streamValid(pieces: []const []const u8) bool {
    var stream: Utf8Stream = .{};
    for (pieces) |piece| if (!stream.feed(piece)) return false;
    return stream.done();
}

test "Utf8Stream says of pieces what validUtf8 says of the whole, whichever way it is cut" {
    // Valid and invalid text of every kind of sequence: ASCII, each length of sequence, overlong forms, surrogates, a lone
    // continuation, a lead with nothing after it, and bytes no sequence has.
    const texts = [_][]const u8{
        "",             "plain ascii",      "\xc3\xa9",             "a\xe2\x82\xacb",   "\xf0\x9f\x98\x80", "\xf0\x9f\x98\x80\xf0\x9f\x98\x81x",
        "\xc0\x80",     "\xe0\x80\x80",     "\xed\xa0\x80",         "\x80",             "\xc3",             "a\xe2\x82",
        "\xf0\x9f\x98", "\xff",             "\xf8\x88\x80\x80\x80", "\xf4\x90\x80\x80", "\xe2\x82\xac\xe2", "ab\xc3\xa9\xc3",
        "\xe2\x28\xa1", "\xf0\x28\x8c\xbc",
    };
    for (texts) |text| {
        const expected = validUtf8(text);
        try std.testing.expectEqual(expected, streamValid(&.{text}));
        for (0..text.len + 1) |first| {
            try std.testing.expectEqual(expected, streamValid(&.{ text[0..first], text[first..] }));
            for (first..text.len + 1) |second| {
                try std.testing.expectEqual(expected, streamValid(&.{ text[0..first], text[first..second], text[second..] }));
            }
        }
        // One byte at a time.
        var stream: Utf8Stream = .{};
        var ok = true;
        for (text) |byte| ok = ok and stream.feed(&.{byte});
        try std.testing.expectEqual(expected, ok and stream.done());
    }
    // Many short strings of bytes that are mostly the high ones sequences are made of.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    const alphabet = [_]u8{ 0x41, 0x7f, 0x80, 0xa0, 0xbf, 0xc2, 0xc3, 0xdf, 0xe0, 0xe1, 0xed, 0xef, 0xf0, 0xf1, 0xf4, 0xf5, 0xff };
    for (0..4000) |_| {
        var buffer: [10]u8 = undefined;
        const len = random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const text = buffer[0..len];
        const expected = validUtf8(text);
        const cut = random.uintAtMost(usize, len);
        const second = cut + random.uintAtMost(usize, len - cut);
        try std.testing.expectEqual(expected, streamValid(&.{ text[0..cut], text[cut..second], text[second..] }));
    }
}
