//! UTF-8 display-width measurement shared by language formatting and editor grids.

const std = @import("std");

/// An incremental display-width writer (UTF-8 aware, editor-matching width policy).
pub const DisplayWidthCounter = struct {
    width: u32,
    pending: [4]u8,
    pending_len: u8,
    buffer: [256]u8,
    writer: std.Io.Writer,

    pub fn init(self: *DisplayWidthCounter) void {
        self.* = .{
            .width = 0,
            .pending = undefined,
            .pending_len = 0,
            .buffer = undefined,
            .writer = undefined,
        };
        self.writer = .{
            .vtable = &.{
                .drain = DisplayWidthCounter.drain,
                .flush = DisplayWidthCounter.flush,
            },
            .buffer = &self.buffer,
        };
    }

    pub fn finish(self: *DisplayWidthCounter) std.Io.Writer.Error!u32 {
        try self.writer.flush();
        return self.width;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *DisplayWidthCounter = @alignCast(@fieldParentPtr("writer", writer));
        self.processBytes(writer.buffered());
        writer.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.processBytes(bytes);
            written += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.processBytes(pattern);
            written += pattern.len;
        }
        return written;
    }

    fn flush(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *DisplayWidthCounter = @alignCast(@fieldParentPtr("writer", writer));
        self.processBytes(writer.buffered());
        writer.end = 0;
        if (self.pending_len > 0) {
            self.width += self.pending_len;
            self.pending_len = 0;
        }
    }

    fn processBytes(self: *DisplayWidthCounter, bytes: []const u8) void {
        for (bytes) |byte| self.processByte(byte);
    }

    fn processByte(self: *DisplayWidthCounter, byte: u8) void {
        if (self.pending_len > 0 and (byte & 0xc0) != 0x80) {
            // Incomplete sequence interrupted by a non-continuation byte: count each pending byte
            // as width 1, then process the new byte normally.
            self.width += self.pending_len;
            self.pending_len = 0;
        }
        if (self.pending_len == 0) {
            if (byte < 0x80) {
                self.width += codepointWidth(byte);
                return;
            }
            if ((byte & 0xc0) == 0x80) {
                self.width += 1;
                return;
            }
        }
        self.pending[self.pending_len] = byte;
        self.pending_len += 1;
        const expected: u8 = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch 1;
        if (self.pending_len == expected) self.flushPending();
    }

    fn flushPending(self: *DisplayWidthCounter) void {
        const bytes = self.pending[0..self.pending_len];
        const codepoint = std.unicode.utf8Decode(bytes) catch {
            self.width += self.pending_len;
            self.pending_len = 0;
            return;
        };
        self.width += codepointWidth(codepoint);
        self.pending_len = 0;
    }
};

pub fn displayWidth(text: []const u8) u32 {
    var counter: DisplayWidthCounter = undefined;
    counter.init();
    counter.processBytes(text);
    if (counter.pending_len > 0) counter.width += counter.pending_len;
    return counter.width;
}

pub fn codepointWidth(codepoint: u21) u32 {
    if (codepoint < 0x20 or (codepoint >= 0x0300 and codepoint <= 0x036F)) return 0;
    if ((codepoint >= 0x1100 and codepoint <= 0x115F) or
        (codepoint >= 0x2E80 and codepoint <= 0xA4CF) or
        (codepoint >= 0xAC00 and codepoint <= 0xD7A3) or
        (codepoint >= 0xF900 and codepoint <= 0xFAFF) or
        (codepoint >= 0xFE10 and codepoint <= 0xFE6F) or
        (codepoint >= 0xFF00 and codepoint <= 0xFF60) or
        (codepoint >= 0xFFE0 and codepoint <= 0xFFE6))
    {
        return 2;
    }
    return 1;
}

test "displayWidth and DisplayWidthCounter agree on valid and malformed UTF-8" {
    const samples = [_][]const u8{
        "hello",
        "你好世界",
        "a\x80b",
        "\xe2\x80你",
        "\xe2\x80\n",
        "\xff\xfe",
    };
    for (samples) |sample| {
        var counter: DisplayWidthCounter = undefined;
        counter.init();
        try counter.writer.writeAll(sample);
        const streamed = try counter.finish();
        try std.testing.expectEqual(displayWidth(sample), streamed);
    }
    // Truncated 2-byte prefix (width 2) followed by CJK char (width 2) = 4.
    try std.testing.expectEqual(@as(u32, 4), displayWidth("\xe2\x80你"));
    // Truncated 2-byte prefix (width 2) followed by control char '\n' (width 0) = 2.
    try std.testing.expectEqual(@as(u32, 2), displayWidth("\xe2\x80\n"));
}
