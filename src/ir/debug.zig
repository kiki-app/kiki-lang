//! Shared read-only context for the IR debug formatters. It resolves the bare ids that the
//! trees store (symbol ids, origin atoms, type ids) back into the names, source snippets, and
//! structural types a reader needs. Built once from a compiled artifact and passed to every
//! format entry point (core, typed, ssa).

const std = @import("std");
const source_mod = @import("../base/source.zig");
const Atom = source_mod.Atom;
const symbol_table = @import("../base/symbol_table.zig");
const type_table = @import("../runtime/type_table.zig");
const syntax = @import("syntax.zig");

const snippet_limit = 28;

/// Trailing comments begin with this marker. Formatters stream it inline, and `flushAligned`
/// locates the first unquoted occurrence on each line to align comments into one column.
pub const comment_marker = "; ";

const Span = struct { start: u32, end: u32 };

pub const Context = struct {
    source: []const u8,
    symbols: *const symbol_table.Table,
    types: *const type_table.Table,
    spans: std.AutoHashMapUnmanaged(u64, Span) = .empty,

    /// Indexes every syntax node's atom -> span so any later tree's origin atom resolves to the
    /// source text it came from. On atom collision the widest span wins, so an origin prints the
    /// whole construct rather than a leaf inside it.
    pub fn init(
        allocator: std.mem.Allocator,
        source: []const u8,
        symbols: *const symbol_table.Table,
        types: *const type_table.Table,
        tree: *const syntax.Tree,
    ) !Context {
        var spans: std.AutoHashMapUnmanaged(u64, Span) = .empty;
        errdefer spans.deinit(allocator);
        var id: syntax.NodeId = 0;
        while (id < tree.nodes.items.len) : (id += 1) {
            const atom = tree.nodeAtom(id);
            if (atom == Atom.root) continue;
            const node_span = tree.nodeSpan(id);
            const span: Span = .{ .start = node_span.start, .end = node_span.end() };
            const gop = try spans.getOrPut(allocator, @bitCast(atom));
            const wider = !gop.found_existing or
                (span.end - span.start) > (gop.value_ptr.end - gop.value_ptr.start);
            if (wider) gop.value_ptr.* = span;
        }
        return .{ .source = source, .symbols = symbols, .types = types, .spans = spans };
    }

    pub fn deinit(self: *Context, allocator: std.mem.Allocator) void {
        self.spans.deinit(allocator);
    }

    pub fn symbolName(self: *const Context, id: u32) []const u8 {
        return self.symbols.name(id);
    }

    /// Emits a trailing comment ; "<snippet>" for an origin atom: the originating source
    /// collapsed to one line and truncated. Emits nothing for the root atom or an unmapped one.
    /// flushAligned later aligns the ;  into a shared column.
    pub fn writeOrigin(self: *const Context, writer: *std.Io.Writer, atom: Atom) std.Io.Writer.Error!void {
        if (atom == Atom.root) return;
        const span = self.spans.get(@bitCast(atom)) orelse return;
        if (span.start > span.end or span.end > self.source.len) return;
        try writer.writeAll(comment_marker);
        try writer.writeByte('"');
        try writeSnippet(writer, self.source[span.start..span.end]);
        try writer.writeByte('"');
    }
};

/// Finds the trailing comment marker outside double-quoted literals, so string constants
/// containing `"; "` on the left side of a line are never mistaken for the comment column.
fn findCommentMarker(line: []const u8) ?usize {
    var in_quotes = false;
    var escaped = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_quotes) {
            if (line[i] == '\\') {
                escaped = true;
            } else if (line[i] == '"') {
                in_quotes = false;
            }
            continue;
        }
        if (line[i] == '"') {
            in_quotes = true;
            continue;
        }
        if (std.mem.startsWith(u8, line[i..], comment_marker)) return i;
    }
    return null;
}

/// Rewrites a section into a column-aligned block: each line's ;  comment is moved to start
/// gap columns past the widest pre-comment content, with the spaces before it trimmed first.
/// Lines without a comment pass through unchanged. The whole section shares one column, so the
/// comments read as a table.
pub fn flushAligned(out: *std.Io.Writer, text: []const u8, gap: usize) std.Io.Writer.Error!void {
    var max_left: usize = 0;
    var measure = std.mem.splitScalar(u8, text, '\n');
    while (measure.next()) |line| {
        const at = findCommentMarker(line) orelse continue;
        max_left = @max(max_left, visibleWidth(std.mem.trimEnd(u8, line[0..at], " ")));
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writeByte('\n');
        first = false;
        const at = findCommentMarker(line) orelse {
            try out.writeAll(line);
            continue;
        };
        const left = std.mem.trimEnd(u8, line[0..at], " ");
        try out.writeAll(left);
        var pad = max_left - visibleWidth(left) + gap;
        while (pad > 0) : (pad -= 1) try out.writeByte(' ');
        try out.writeAll(line[at..]);
    }
}

/// Codepoint count: a cheap stand-in for display width that keeps multi-byte identifiers from
/// throwing the alignment off by their extra bytes.
fn visibleWidth(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) count += 1;
    }
    return count;
}

/// Collapses internal whitespace runs to single spaces and caps the length by codepoint so a
/// multi-line or long construct stays a tidy inline tag without splitting UTF-8 sequences.
fn writeSnippet(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var written: usize = 0;
    var pending_space = false;
    var index: usize = 0;
    while (index < text.len) {
        const c = text[index];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            pending_space = written > 0;
            index += 1;
            continue;
        }
        if (written >= snippet_limit) {
            try writer.writeAll("…");
            return;
        }
        if (pending_space) {
            try writer.writeByte(' ');
            written += 1;
            pending_space = false;
            if (written >= snippet_limit) {
                try writer.writeAll("…");
                return;
            }
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(index + seq_len, text.len);
        try writer.writeAll(text[index..end]);
        written += 1;
        index = end;
    }
}

test "flushAligned ignores comment marker inside quoted strings" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const input =
        \\r0 = const_str "a; b" ; "origin 1"
        \\r1 = const_val 1 ; "origin 2"
    ;
    try flushAligned(&out.writer, input, 2);
    try std.testing.expectEqualStrings(
        \\r0 = const_str "a; b"  ; "origin 1"
        \\r1 = const_val 1       ; "origin 2"
    , out.written());
}

test "writeSnippet truncates on UTF-8 codepoint boundaries" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // 30 3-byte UTF-8 codepoints ("あ" * 30).
    const text = "ああああああああああああああああああああああああああああああ";
    try writeSnippet(&out.writer, text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "…"));
}
