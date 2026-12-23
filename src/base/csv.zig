//! RFC-4180 streaming CSV parser.
//! Emits fields one at a time so callers can populate typed columns without an intermediate table.
//! Supports `"..."` quoting with `""` escapes, `\n`/`\r\n`/`\r` line endings, and configurable
//! delimiters (default `,`).

const std = @import("std");

pub const ParseError = error{
    UnterminatedQuote,
    InvalidQuote,
    OutOfMemory,
};

pub const Parser = struct {
    bytes: []const u8,
    pos: usize = 0,
    delimiter: u8 = ',',
    /// Set when a delimiter immediately precedes EOF so the trailing empty field is still emitted.
    pending_empty: bool = false,
    /// Unescaped field scratch buffer; reused across calls, so callers must copy returned slices
    /// before calling `nextField` again.
    scratch: std.ArrayList(u8) = .empty,

    pub fn init(bytes: []const u8) Parser {
        return .{ .bytes = bytes };
    }

    pub fn deinit(self: *Parser, allocator: std.mem.Allocator) void {
        self.scratch.deinit(allocator);
    }

    /// True when no more fields remain.
    pub fn eof(self: Parser) bool {
        return self.pos >= self.bytes.len and !self.pending_empty;
    }

    /// Reads the next field, or null at EOF. Sets `row_end.* = true` when the field ends a row.
    pub fn nextField(
        self: *Parser,
        allocator: std.mem.Allocator,
        row_end: *bool,
    ) ParseError!?[]const u8 {
        if (self.pending_empty) {
            self.pending_empty = false;
            row_end.* = true;
            return "";
        }
        if (self.pos >= self.bytes.len) return null;

        const quoted = self.bytes[self.pos] == '"';
        const result: []const u8 = if (quoted)
            try self.readQuoted(allocator)
        else
            self.readUnquoted();

        if (self.pos >= self.bytes.len) {
            row_end.* = true;
        } else if (self.bytes[self.pos] == self.delimiter) {
            self.pos += 1;
            row_end.* = false;
            if (self.pos == self.bytes.len) self.pending_empty = true;
        } else if (self.bytes[self.pos] == '\n') {
            self.pos += 1;
            row_end.* = true;
        } else if (self.bytes[self.pos] == '\r') {
            self.pos += 1;
            if (self.pos < self.bytes.len and self.bytes[self.pos] == '\n') self.pos += 1;
            row_end.* = true;
        } else {
            return error.InvalidQuote;
        }
        return result;
    }

    fn readUnquoted(self: *Parser) []const u8 {
        const start = self.pos;
        while (self.pos < self.bytes.len) {
            const c = self.bytes[self.pos];
            if (c == self.delimiter or c == '\n' or c == '\r') break;
            self.pos += 1;
        }
        return self.bytes[start..self.pos];
    }

    fn readQuoted(self: *Parser, allocator: std.mem.Allocator) ParseError![]const u8 {
        self.pos += 1; // opening quote
        self.scratch.clearRetainingCapacity();
        const body_start = self.pos;

        // Fast path: zero-copy slice when no escaped quotes appear.
        var had_escape = false;
        while (self.pos < self.bytes.len) {
            if (self.bytes[self.pos] == '"') {
                if (self.pos + 1 < self.bytes.len and self.bytes[self.pos + 1] == '"') {
                    had_escape = true;
                    break;
                }
                const slice = self.bytes[body_start..self.pos];
                self.pos += 1;
                return slice;
            }
            self.pos += 1;
        }
        if (!had_escape) return error.UnterminatedQuote;

        // Slow path: unescape `""` into `scratch`.
        try self.scratch.appendSlice(allocator, self.bytes[body_start..self.pos]);
        while (self.pos < self.bytes.len) {
            const c = self.bytes[self.pos];
            if (c == '"') {
                if (self.pos + 1 < self.bytes.len and self.bytes[self.pos + 1] == '"') {
                    try self.scratch.append(allocator, '"');
                    self.pos += 2;
                    continue;
                }
                self.pos += 1;
                return self.scratch.items;
            }
            try self.scratch.append(allocator, c);
            self.pos += 1;
        }
        return error.UnterminatedQuote;
    }
};

test "simple comma separated" {
    var p: Parser = .init("a,b,c\n1,2,3\n");
    defer p.deinit(std.testing.allocator);
    var end = false;
    try std.testing.expectEqualStrings("a", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("b", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("c", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
    try std.testing.expectEqualStrings("1", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expectEqualStrings("2", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expectEqualStrings("3", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
    try std.testing.expect((try p.nextField(std.testing.allocator, &end)) == null);
    try std.testing.expect(p.eof());
}

test "quoted with escape and commas" {
    var p: Parser = .init("\"hello, world\",\"\"\"quoted\"\"\"\n");
    defer p.deinit(std.testing.allocator);
    var end = false;
    try std.testing.expectEqualStrings("hello, world", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("\"quoted\"", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
}

test "crlf line endings" {
    var p: Parser = .init("a,b\r\nc,d\r\n");
    defer p.deinit(std.testing.allocator);
    var end = false;
    _ = try p.nextField(std.testing.allocator, &end);
    _ = try p.nextField(std.testing.allocator, &end);
    try std.testing.expect(end);
    try std.testing.expectEqualStrings("c", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expectEqualStrings("d", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
}

test "empty fields and trailing delimiter at EOF" {
    var p: Parser = .init(",,\n");
    defer p.deinit(std.testing.allocator);
    var end = false;
    try std.testing.expectEqualStrings("", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
    try std.testing.expect((try p.nextField(std.testing.allocator, &end)) == null);

    var p2: Parser = .init("a,");
    defer p2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a", (try p2.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expect(!p2.eof());
    try std.testing.expectEqualStrings("", (try p2.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
    try std.testing.expect(p2.eof());
    try std.testing.expect((try p2.nextField(std.testing.allocator, &end)) == null);
}

test "no trailing newline" {
    var p: Parser = .init("a,b");
    defer p.deinit(std.testing.allocator);
    var end = false;
    try std.testing.expectEqualStrings("a", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(!end);
    try std.testing.expectEqualStrings("b", (try p.nextField(std.testing.allocator, &end)).?);
    try std.testing.expect(end);
    try std.testing.expect((try p.nextField(std.testing.allocator, &end)) == null);
}

test "malformed quoting returns error" {
    var p1: Parser = .init("\"unterminated");
    defer p1.deinit(std.testing.allocator);
    var end = false;
    try std.testing.expectError(error.UnterminatedQuote, p1.nextField(std.testing.allocator, &end));

    var p2: Parser = .init("\"foo\"bar,baz");
    defer p2.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidQuote, p2.nextField(std.testing.allocator, &end));
}
