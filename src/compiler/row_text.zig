//! The cells of one line of table text, read without the parser: whitespace separates cells,
//! and a quoted string or a parenthesized group is one cell. Shared by the parser's row
//! heuristics and external edit tools so they agree on what a row's cells are.

const std = @import("std");

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn text(self: Span, line: []const u8) []const u8 {
        return line[self.start..self.end];
    }
};

/// Appends the cell spans of `line`, stopping at any line break.
pub fn cellSpans(allocator: std.mem.Allocator, line: []const u8, out: *std.ArrayList(Span)) !void {
    var index: usize = 0;
    while (nextCell(line, &index)) |span| {
        try out.append(allocator, span);
    }
}

/// The number of cells on `line`, stopping at any line break.
pub fn cellCount(line: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (nextCell(line, &index) != null) {
        count += 1;
    }
    return count;
}

fn nextCell(line: []const u8, index: *usize) ?Span {
    while (index.* < line.len) {
        switch (line[index.*]) {
            ' ', '\t', '\r' => index.* += 1,
            '\n' => {
                index.* = line.len;
                return null;
            },
            else => {
                const start = index.*;
                index.* = cellEnd(line, start);
                return .{ .start = @intCast(start), .end = @intCast(index.*) };
            },
        }
    }
    return null;
}

/// The end of the cell starting at `start`: quoted strings (with escapes and `\(` splices),
/// backtick identifiers, balanced `(...)`/`[...]`/`{...}` groups (with optional leading `-`/`:`
/// prefix), or the next whitespace/newline.
fn cellEnd(line: []const u8, start: usize) usize {
    var index = start;
    // Allow unary prefix `-` or type annotation `:` directly before a delimited cell.
    while (index < line.len and (line[index] == '-' or line[index] == ':')) : (index += 1) {}
    if (index < line.len) {
        switch (line[index]) {
            '"' => return scanString(line, index, 0),
            '`' => return scanBacktick(line, index),
            '(' => return scanDelimited(line, index, '(', ')', 0),
            '[' => return scanDelimited(line, index, '[', ']', 0),
            '{' => return scanDelimited(line, index, '{', '}', 0),
            else => {},
        }
    }
    index = start;
    while (index < line.len) : (index += 1) {
        switch (line[index]) {
            ' ', '\t', '\r', '\n' => return index,
            else => {},
        }
    }
    return line.len;
}

const max_nesting_depth: u32 = 64;

fn scanString(line: []const u8, start: usize, nest: u32) usize {
    var index = start + 1;
    while (index < line.len) {
        const c = line[index];
        if (c == '\n') return index;
        if (c == '\\') {
            if (index + 1 < line.len and line[index + 1] == '(' and nest < max_nesting_depth) {
                index = scanDelimited(line, index + 1, '(', ')', nest + 1);
                continue;
            }
            if (index + 1 < line.len and line[index + 1] == '\n') return index + 1;
            index += 2;
            continue;
        }
        index += 1;
        if (c == '"') return index;
    }
    return line.len;
}

fn scanBacktick(line: []const u8, start: usize) usize {
    var index = start + 1;
    while (index < line.len) : (index += 1) {
        if (line[index] == '\n') return index;
        if (line[index] == '`') return index + 1;
    }
    return line.len;
}

fn scanDelimited(line: []const u8, start: usize, open: u8, close: u8, nest: u32) usize {
    var index = start;
    var depth: usize = 0;
    while (index < line.len) {
        const c = line[index];
        if (c == '\n') return index;
        if (c == '"') {
            index = if (nest < max_nesting_depth) scanString(line, index, nest + 1) else index + 1;
            continue;
        }
        if (c == '`') {
            index = scanBacktick(line, index);
            continue;
        }
        index += 1;
        if (c == open) {
            depth += 1;
        } else if (c == close) {
            depth -= 1;
            if (depth == 0) return index;
        }
    }
    return line.len;
}

test "cells split on whitespace with quotes and groups kept whole" {
    const line = "  1   \"Ada Park\"  (bold \"x y\")   true ";
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(std.testing.allocator);
    try cellSpans(std.testing.allocator, line, &spans);
    try std.testing.expectEqual(@as(usize, 4), spans.items.len);
    try std.testing.expectEqualStrings("1", spans.items[0].text(line));
    try std.testing.expectEqualStrings("\"Ada Park\"", spans.items[1].text(line));
    try std.testing.expectEqualStrings("(bold \"x y\")", spans.items[2].text(line));
    try std.testing.expectEqualStrings("true", spans.items[3].text(line));
    try std.testing.expectEqual(@as(usize, 4), cellCount(line));
    try std.testing.expectEqual(@as(usize, 1), cellCount("\"unterminated string"));
    try std.testing.expectEqual(@as(usize, 0), cellCount("   "));
}

test "delimited cells respect nested strings, brackets, records, and interpolation" {
    const line = "(f \")\" \"a\") [1 2 3] {a = 1 b = 2} \"hi \\(f \"x y\")!\" -(1 + 2) `col name`";
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(std.testing.allocator);
    try cellSpans(std.testing.allocator, line, &spans);
    try std.testing.expectEqual(@as(usize, 6), spans.items.len);
    try std.testing.expectEqualStrings("(f \")\" \"a\")", spans.items[0].text(line));
    try std.testing.expectEqualStrings("[1 2 3]", spans.items[1].text(line));
    try std.testing.expectEqualStrings("{a = 1 b = 2}", spans.items[2].text(line));
    try std.testing.expectEqualStrings("\"hi \\(f \"x y\")!\"", spans.items[3].text(line));
    try std.testing.expectEqualStrings("-(1 + 2)", spans.items[4].text(line));
    try std.testing.expectEqualStrings("`col name`", spans.items[5].text(line));
    try std.testing.expectEqual(@as(usize, 6), cellCount(line));
    try std.testing.expectEqual(@as(usize, 2), cellCount("a b\nc d"));
}
