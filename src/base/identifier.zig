//! The language's rule for what an identifier is. The lexer scans by it, and anything that
//! prints a name as source (a type, a value, the formatter) quotes by it.

const std = @import("std");

/// Whether a name scans back as a single plain identifier token; any other name must be
/// backtick-quoted to round-trip (the formatter re-quotes with this).
pub fn isPlain(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "_")) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    var first = true;
    while (it.nextCodepoint()) |cp| {
        if (first) {
            if (!isStart(cp)) return false;
            first = false;
        } else if (!isContinue(cp)) return false;
    }
    return true;
}

pub fn isStart(cp: u21) bool {
    if (cp < 0x80) return isAsciiStart(@intCast(cp));
    return isNonAscii(cp);
}

pub fn isContinue(cp: u21) bool {
    if (cp < 0x80) return isAsciiContinue(@intCast(cp));
    return isNonAscii(cp);
}

fn isNonAscii(cp: u21) bool {
    return cp >= 0x80 and !isUnicodeWhitespace(cp) and !isControl(cp);
}

pub fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0009...0x000d,
        0x0020,
        0x0085,
        0x00a0,
        0x1680,
        0x2000...0x200a,
        0x2028,
        0x2029,
        0x202f,
        0x205f,
        0x3000,
        => true,
        else => false,
    };
}

fn isControl(cp: u21) bool {
    return cp <= 0x001f or (cp >= 0x007f and cp <= 0x009f);
}

fn isAsciiStart(c: u8) bool {
    return isAsciiAlpha(c) or c == '_';
}

pub fn isAsciiContinue(c: u8) bool {
    return isAsciiStart(c) or isDigit(c) or c == '-';
}

fn isAsciiAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
