//! `Uuid`, and the text that carries it where a format has no form of its own for one.

const std = @import("std");

/// A UUID (RFC 9562): its 16 bytes in the order of the text. Any 16 bytes are one: the version and the variant are not checked.
pub const Uuid = struct {
    bytes: [16]u8,

    /// The length of the text: 32 digits in groups of 8, 4, 4, 4 and 12, with a hyphen between them.
    pub const text_len = 36;

    /// Where the two digits of each byte are in the text.
    const places = [16]u8{ 0, 2, 4, 6, 9, 11, 14, 16, 19, 21, 24, 26, 28, 30, 32, 34 };
    const hyphens = [4]u8{ 8, 13, 18, 23 };

    /// The text in lowercase, which every write puts out.
    pub fn text(self: Uuid) [text_len]u8 {
        var out: [text_len]u8 = undefined;
        for (hyphens) |at| out[at] = '-';
        for (self.bytes, places) |byte, at| out[at..][0..2].* = std.fmt.hex(byte);
        return out;
    }

    /// The UUID of its text, with digits of either case. A text of any other form is `error.InvalidUuid`: braces, a prefix such as
    /// `urn:uuid:`, and hyphens that are missing or elsewhere.
    pub fn parse(bytes: []const u8) error{InvalidUuid}!Uuid {
        if (bytes.len != text_len) return error.InvalidUuid;
        for (hyphens) |at| if (bytes[at] != '-') return error.InvalidUuid;
        var out: Uuid = undefined;
        for (&out.bytes, places) |*byte, at| {
            const high = std.fmt.charToDigit(bytes[at], 16) catch return error.InvalidUuid;
            const low = std.fmt.charToDigit(bytes[at + 1], 16) catch return error.InvalidUuid;
            byte.* = high << 4 | low;
        }
        return out;
    }

    /// The UUID whose bytes are `bytes`; another length than 16 is `error.InvalidUuid`.
    pub fn fromBytes(bytes: []const u8) error{InvalidUuid}!Uuid {
        if (bytes.len != 16) return error.InvalidUuid;
        return .{ .bytes = bytes[0..16].* };
    }
};
