//! Document layout: turns a flat .prose node (a run of prose lines plus its inline \( ) escape
//! children) into a sequence of Lines with block roles resolved once: headings, paragraphs, and
//! offside-nested lists with continuation. Both the html and span backends walk this instead of
//! re-recognizing structure per line. Pure over the parse tree + source bytes.

const std = @import("std");
const syntax = @import("../ir/syntax.zig");
const source_mod = @import("../base/source.zig");

pub const Atom = source_mod.Atom;

pub const Role = enum {
    blank, // an empty line: breaks paragraphs, keeps open lists
    heading, // #/##/###: level is 1..3
    paragraph, // ordinary prose; level 0
    item, // a -/+ list item; level is the 1-based nesting depth
    continuation, // a non-marker line indented into the current item; level is the item's depth
};

pub const InlineKind = enum {
    text,
    escape,
    /// Authored `\\(` whose rendered face drops the first backslash.
    /// A balanced parenthesized suffix stays in the same range so touching any of it can reveal
    /// the complete source form in the IDE.
    escaped,
    /// A backtick code span; [start, end) includes the delimiters, the body is [start+1, end-1).
    code,
};

/// One inline piece of a line: literal source text, an \( ) escape resolved by atom, or a
/// backtick code span.
pub const Inline = struct {
    kind: InlineKind,
    start: u32 = 0,
    end: u32 = 0,
    atom: Atom = Atom.root,
};

pub const Line = struct {
    role: Role,
    source_start: u32 = 0,
    source_end: u32 = 0,
    // Where inline content begins: past the heading or list marker (and its indent) for marked
    // lines, past leading whitespace otherwise. [source_start, content_start) is marker chrome.
    content_start: u32 = 0,
    level: u8 = 0,
    ordered: bool = false,
    ordinal: u32 = 0,
    // Whether this line opens a new paragraph (vs. soft-continuing the previous line in the same
    // block). Newlines are significant: a non-paragraph-starting line is a hard break within the
    // current paragraph; a paragraph-starting one ends the previous paragraph and begins another.
    starts_para: bool = false,
    // For item lines: the item contains a blank-separated paragraph, so its content is wrapped in
    // paragraphs (a "loose" item) rather than rendered inline.
    loose: bool = false,
    inlines: []const Inline,
};

const max_depth = 16;

const Level = struct { marker_indent: u32, ordered: bool, counter: u32 };

const Builder = struct {
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: []const u8,
    children: []const u32,
    child_index: usize = 0,
    levels: [max_depth]Level = undefined,
    depth: usize = 0,

    /// Inlines for the absolute source range [start, end), splitting around \( ) inline code,
    /// escaped inline code, and backtick code spans, consuming the prose node's expression
    /// children in order. Only a lone \( opens inline code, matching the parser.
    /// A code span never contains \(: the parser has already claimed such a region as an escape
    /// child, so the opening backtick stays literal to keep child consumption in sync.
    fn inlines(self: *Builder, start: u32, end: u32) ![]const Inline {
        var list: std.ArrayList(Inline) = .empty;
        var run = start;
        var i = start;
        while (i < end) {
            if (self.source[i] == '\\' and i + 1 < end and self.source[i + 1] == '(') {
                if (i > run) try list.append(self.allocator, .{ .kind = .text, .start = run, .end = i });
                const escape_end = escapeEnd(self.source, i, end);
                const atom = if (self.child_index < self.children.len)
                    self.tree.nodeAtom(self.children[self.child_index])
                else
                    Atom.root;
                self.child_index += 1;
                try list.append(self.allocator, .{ .kind = .escape, .start = i, .end = @intCast(escape_end), .atom = atom });
                i = escape_end;
                run = i;
            } else if (escapedInlineEnd(self.source, i, end)) |escaped_end| {
                if (i > run) try list.append(self.allocator, .{ .kind = .text, .start = run, .end = i });
                try list.append(self.allocator, .{ .kind = .escaped, .start = i, .end = escaped_end });
                i = escaped_end;
                run = i;
            } else if (self.source[i] == '`') {
                if (codeSpanEnd(self.source, i, end)) |close| {
                    if (i > run) try list.append(self.allocator, .{ .kind = .text, .start = run, .end = i });
                    try list.append(self.allocator, .{ .kind = .code, .start = i, .end = close + 1 });
                    i = close + 1;
                    run = i;
                } else {
                    i += 1;
                }
            } else {
                i += 1;
            }
        }
        if (end > run) try list.append(self.allocator, .{ .kind = .text, .start = run, .end = end });
        return list.items;
    }
};

/// The end just past a live inline escape whose `\(` opener sits at `start`: its balanced closing
/// paren, counting every raw paren the way the parser's escape consumption does, or `end` when the
/// escape never closes in the range.
pub fn escapeEnd(source: []const u8, start: u32, end: u32) u32 {
    var depth: usize = 0;
    var j = start + 1;
    while (j < end) : (j += 1) {
        if (source[j] == '(') depth += 1;
        if (source[j] == ')') {
            depth -= 1;
            if (depth == 0) return j + 1;
        }
    }
    return end;
}

/// The projected range for an escaped inline-code opener at `start`, or null for ordinary text.
/// An incomplete parenthesized face still projects the two-byte `\\` prefix.
pub fn escapedInlineEnd(source: []const u8, start: u32, end: u32) ?u32 {
    if (start + 2 >= end or source[start] != '\\' or source[start + 1] != '\\' or source[start + 2] != '(') return null;
    return escapedInlineCodeEnd(source, start + 2, end) orelse start + 2;
}

/// The end just past a balanced escaped inline-code face. A nested live inline-code or backtick
/// span keeps the pair as its own escaped range so the ordinary scanner can still claim that child.
fn escapedInlineCodeEnd(source: []const u8, open: u32, end: u32) ?u32 {
    var depth: usize = 0;
    var pos = open;
    while (pos < end) : (pos += 1) {
        if (pos > open and source[pos] == '`') return null;
        if (pos > open and source[pos] == '\\' and pos + 1 < end) {
            if (source[pos + 1] == '(') return null;
            if (source[pos + 1] == '\\') pos += 1;
            continue;
        }
        if (source[pos] == '(') depth += 1;
        if (source[pos] == ')') {
            depth -= 1;
            if (depth == 0) return pos + 1;
        }
    }
    return null;
}

/// The closing backtick of a code span opened at `open`, or null when the span would be empty,
/// unterminated on the line, or would swallow an inline escape.
pub fn codeSpanEnd(source: []const u8, open: u32, end: u32) ?u32 {
    var j = open + 1;
    while (j < end) : (j += 1) {
        if (source[j] == '`') return if (j == open + 1) null else j;
        // The prose parser leaves an authored `\\(` literal in the prose span. Skip the pair as
        // one unit so its second backslash is not mistaken for a live `\(` expression opener.
        if (source[j] == '\\' and j + 2 < end and source[j + 1] == '\\' and source[j + 2] == '(') {
            j += 1;
            continue;
        }
        if (source[j] == '\\' and j + 1 < end and source[j + 1] == '(') return null;
    }
    return null;
}

/// Resolves a prose node into layout lines. Allocations come from allocator (use an arena and free
/// it after the lines are walked).
pub fn build(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: []const u8,
    prose_node: syntax.NodeId,
) ![]const Line {
    const span = tree.nodeSpan(prose_node);
    var builder: Builder = .{
        .allocator = allocator,
        .tree = tree,
        .source = source,
        .children = tree.extras(prose_node),
    };

    var lines: std.ArrayList(Line) = .empty;
    var last_role: ?Role = null;
    var pos = span.start;
    const end = span.end();
    while (pos < end) {
        var line_end = pos;
        while (line_end < end and source[line_end] != '\n') line_end += 1;

        var indent = pos;
        while (indent < line_end and (source[indent] == ' ' or source[indent] == '\t')) indent += 1;
        const indent_col: u32 = indent - pos;
        const rest = source[indent..line_end];

        var line: Line = undefined;
        if (rest.len == 0) {
            // A blank line is transparent to structure (it never closes a list); whether following
            // text stays in an item is decided by that text's indentation, since editors strip a
            // blank line's trailing whitespace.
            line = .{ .role = .blank, .content_start = pos, .inlines = &.{} };
        } else if (headingLevel(rest)) |level| {
            builder.depth = 0;
            const content = @min(indent + level + 1, line_end);
            line = .{
                .role = .heading,
                .level = level,
                .content_start = content,
                .inlines = try builder.inlines(content, line_end),
            };
        } else if (listMarker(rest)) |ordered| {
            resolveDepth(&builder, indent_col, ordered);
            const lvl = &builder.levels[builder.depth - 1];
            lvl.counter += 1;
            const content = @min(indent + 2, line_end);
            line = .{
                .role = .item,
                .level = @intCast(builder.depth),
                .ordered = ordered,
                .ordinal = lvl.counter,
                .starts_para = true,
                .content_start = content,
                .inlines = try builder.inlines(content, line_end),
            };
        } else if (builder.depth > 0 and indent_col >= builder.levels[builder.depth - 1].marker_indent + 2) {
            line = .{
                .role = .continuation,
                .level = @intCast(builder.depth),
                .starts_para = last_role != .continuation and last_role != .item,
                .content_start = indent,
                .inlines = try builder.inlines(indent, line_end),
            };
        } else {
            builder.depth = 0;
            line = .{
                .role = .paragraph,
                .starts_para = last_role != .paragraph,
                .content_start = indent,
                .inlines = try builder.inlines(indent, line_end),
            };
        }

        line.source_start = pos;
        line.source_end = line_end;
        try lines.append(allocator, line);
        last_role = line.role;
        pos = line_end + 1;
    }

    // An item whose body has a blank-separated paragraph (a continuation that starts a paragraph) is
    // loose: its paragraphs render wrapped rather than inline.
    var open_item: [max_depth]usize = undefined;
    for (lines.items, 0..) |ln, idx| {
        switch (ln.role) {
            .item => open_item[ln.level - 1] = idx,
            .continuation => if (ln.starts_para and ln.level > 0) {
                lines.items[open_item[ln.level - 1]].loose = true;
            },
            else => {},
        }
    }
    return lines.items;
}

/// Updates the open-list stack for a marker at indent: dedent past deeper levels, open a new level
/// when indented further, otherwise stay at the matching level. Leaves depth >= 1.
fn resolveDepth(b: *Builder, indent: u32, ordered: bool) void {
    while (b.depth > 0 and indent < b.levels[b.depth - 1].marker_indent) b.depth -= 1;
    if (b.depth == 0 or indent > b.levels[b.depth - 1].marker_indent) {
        if (b.depth < max_depth) {
            b.levels[b.depth] = .{ .marker_indent = indent, .ordered = ordered, .counter = 0 };
            b.depth += 1;
        }
    } else if (b.levels[b.depth - 1].ordered != ordered) {
        b.levels[b.depth - 1].ordered = ordered;
        b.levels[b.depth - 1].counter = 0;
    }
}

fn headingLevel(rest: []const u8) ?u8 {
    if (std.mem.startsWith(u8, rest, "### ")) return 3;
    if (std.mem.startsWith(u8, rest, "## ")) return 2;
    if (std.mem.startsWith(u8, rest, "# ")) return 1;
    return null;
}

fn listMarker(rest: []const u8) ?bool {
    if (std.mem.startsWith(u8, rest, "- ")) return false;
    if (std.mem.startsWith(u8, rest, "+ ")) return true;
    return null;
}
