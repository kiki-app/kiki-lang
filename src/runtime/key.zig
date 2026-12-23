//! Row keys made by the runtime (`table.new-key`, and insert filling an omitted key): eight
//! characters, a letter then letters and digits, so a key lexes as a bareword in a table cell
//! and never as a number. Two draws of host randomness make one key.

const std = @import("std");

pub const len = 8;

/// Alphabet of a key after its first character; the first is a letter from the front of it.
const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";

/// A key from two draws of random bits. The first draw's low bits pick the letter; each later
/// character takes six bits, and a value past the alphabet folds back, which skews nothing a
/// key cares about.
pub fn format(draws: [2]u64) [len]u8 {
    var text: [len]u8 = undefined;
    var bits = draws[0];
    text[0] = alphabet[@intCast(bits % 26)];
    bits >>= 8;
    for (text[1..], 1..) |*c, i| {
        if (i == 5) bits = draws[1];
        c.* = alphabet[@intCast((bits & 0x3f) % alphabet.len)];
        bits >>= 6;
    }
    return text;
}

test "a key starts with a letter and stays in its alphabet" {
    const key = format(.{ 0xffff_ffff_ffff_ffff, 0x0123_4567_89ab_cdef });
    try std.testing.expect(std.ascii.isAlphabetic(key[0]));
    for (key) |c| try std.testing.expect(std.mem.indexOfScalar(u8, alphabet, c) != null);
    try std.testing.expect(!std.mem.eql(u8, &format(.{ 1, 2 }), &format(.{ 3, 4 })));
}
