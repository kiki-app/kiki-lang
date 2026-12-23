//! Documentation lookup for compiler-owned language items, extracting target section lead
//! paragraphs from the embedded `doc/*.ki` chapters.

const std = @import("std");
const language_item = @import("../compiler/language_item.zig");

pub const Chapter = struct {
    path: []const u8,
    text: []const u8,
};

pub const chapters = [_]Chapter{
    .{ .path = "doc/dev-tour.ki", .text = @embedFile("doc/dev-tour.ki") },
    .{ .path = "doc/type.ki", .text = @embedFile("doc/type.ki") },
    .{ .path = "doc/table.ki", .text = @embedFile("doc/table.ki") },
    .{ .path = "doc/query.ki", .text = @embedFile("doc/query.ki") },
    .{ .path = "doc/chart.ki", .text = @embedFile("doc/chart.ki") },
    .{ .path = "doc/markup.ki", .text = @embedFile("doc/markup.ki") },
    .{ .path = "doc/ui.ki", .text = @embedFile("doc/ui.ki") },
    .{ .path = "doc/effect.ki", .text = @embedFile("doc/effect.ki") },
    .{ .path = "doc/program.ki", .text = @embedFile("doc/program.ki") },
};

pub const FormDoc = struct {
    signature: []const u8,
    summary: []const u8,
    body: []const u8,
    chapter: []const u8,
};

/// Pre-indexed at comptime from `language_item.items` and the embedded `doc/*.ki` chapters so
/// hover and completion lookups are O(1) with zero runtime scanning.
const preindexed: [language_item.items.len]?FormDoc = blk: {
    @setEvalBranchQuota(2_000_000);
    var table: [language_item.items.len]?FormDoc = undefined;
    for (language_item.items, 0..) |item, i| {
        const chapter = chapterByPath(item.doc.path) orelse {
            table[i] = null;
            continue;
        };
        const section = sectionDoc(chapter.text, item.doc.anchor) orelse {
            table[i] = null;
            continue;
        };
        table[i] = .{
            .signature = item.signature,
            .summary = section.summary,
            .body = section.body,
            .chapter = chapter.path,
        };
    }
    break :blk table;
};

pub fn find(name: []const u8) ?FormDoc {
    const item = language_item.findReference(name) orelse return null;
    return findItem(item);
}

pub fn findItem(item: *const language_item.Item) ?FormDoc {
    const base = @intFromPtr(&language_item.items[0]);
    const addr = @intFromPtr(item);
    const span = language_item.items.len * @sizeOf(language_item.Item);
    if (addr >= base and addr < base + span and (addr - base) % @sizeOf(language_item.Item) == 0) {
        return preindexed[(addr - base) / @sizeOf(language_item.Item)];
    }
    const chapter = chapterByPath(item.doc.path) orelse return null;
    const section = sectionDoc(chapter.text, item.doc.anchor) orelse return null;
    return .{
        .signature = item.signature,
        .summary = section.summary,
        .body = section.body,
        .chapter = chapter.path,
    };
}

fn chapterByPath(path: []const u8) ?*const Chapter {
    for (&chapters) |*chapter| {
        if (std.mem.eql(u8, chapter.path, path)) return chapter;
    }
    return null;
}

fn targetSectionCount(target: language_item.DocTarget) usize {
    const chapter = chapterByPath(target.path) orelse return 0;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, chapter.text, '\n');
    while (lines.next()) |line| {
        if (headingText(line)) |heading| {
            if (slugMatches(heading, target.anchor)) count += 1;
        }
    }
    return count;
}

const SectionDoc = struct {
    summary: []const u8,
    body: []const u8,
};

// The lead paragraph after the matching heading: skip blank lines, then take the run of prose
// lines up to the next blank line, heading, or `>` cell. First line is the summary, the rest is
// the body: the section-side mirror of doc.zig's docstring rule.
fn sectionDoc(text: []const u8, name: []const u8) ?SectionDoc {
    var pos: usize = 0;
    while (pos <= text.len) {
        const line_start = pos;
        const nl = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[line_start..nl];
        pos = nl + 1;
        const heading = headingText(line) orelse continue;
        if (!slugMatches(heading, name)) continue;
        var summary: []const u8 = "";
        var body_start: usize = 0;
        var body_end: usize = 0;
        while (pos <= text.len) {
            const cand_start = pos;
            const cand_nl = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
            const candidate = text[cand_start..cand_nl];
            pos = cand_nl + 1;
            const trimmed = std.mem.trim(u8, candidate, " \t\r");
            if (trimmed.len == 0) {
                if (summary.len == 0) continue;
                break;
            }
            if (trimmed[0] == '#' or trimmed[0] == '>') break;
            if (summary.len == 0) {
                summary = trimmed;
            } else {
                if (body_end == 0) body_start = cand_start;
                body_end = cand_start + candidate.len;
            }
        }
        if (summary.len == 0) return null;
        return .{
            .summary = summary,
            .body = if (body_end == 0) "" else std.mem.trim(u8, text[body_start..body_end], " \t\r"),
        };
    }
    return null;
}

fn headingText(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] != '#') return null;
    var level: usize = 0;
    while (level < trimmed.len and trimmed[level] == '#') level += 1;
    if (level >= trimmed.len or trimmed[level] != ' ') return null;
    return std.mem.trim(u8, trimmed[level..], " \t");
}

// Slug equality: the heading's alphanumeric runs, lowercased and joined by single dashes, must
// equal the name exactly. `## Select` matches `select`; `## Type-of` matches `type-of`;
// `## Select and filter` matches nothing single-worded.
fn slugMatches(heading: []const u8, name: []const u8) bool {
    var i: usize = 0;
    var pending_dash = false;
    for (heading) |char| {
        if (std.ascii.isAlphanumeric(char)) {
            if (pending_dash and i != 0) {
                if (i >= name.len or name[i] != '-') return false;
                i += 1;
            }
            pending_dash = false;
            if (i >= name.len or name[i] != std.ascii.toLower(char)) return false;
            i += 1;
        } else {
            pending_dash = true;
        }
    }
    return i == name.len;
}

test "slug matching" {
    try std.testing.expect(slugMatches("Select", "select"));
    try std.testing.expect(slugMatches("Type-of", "type-of"));
    try std.testing.expect(slugMatches("Type of", "type-of"));
    try std.testing.expect(!slugMatches("Select and filter", "select"));
    try std.testing.expect(!slugMatches("Selection", "select"));
    try std.testing.expect(!slugMatches("Sorting", "sort"));
}

test "every language item resolves to exactly one section in its target chapter" {
    for (&language_item.items) |*item| {
        try std.testing.expectEqual(@as(usize, 1), targetSectionCount(item.doc));
        const doc = findItem(item).?;
        try std.testing.expect(doc.summary.len > 0);
        try std.testing.expect(doc.signature.len > 0);
    }
}

test "items can share a substantial documentation section while keeping their signatures" {
    const int_doc = find("type.int").?;
    const string_doc = find("type.string").?;
    try std.testing.expectEqualStrings("doc/type.ki", int_doc.chapter);
    try std.testing.expectEqualStrings(int_doc.chapter, string_doc.chapter);
    try std.testing.expectEqualStrings(int_doc.summary, string_doc.summary);
    try std.testing.expectEqualStrings(":int", int_doc.signature);
    try std.testing.expectEqualStrings(":string", string_doc.signature);
}

test "find extracts the section lead paragraph" {
    const doc = find("select").?;
    try std.testing.expectEqualStrings("doc/query.ki", doc.chapter);
    try std.testing.expect(std.mem.startsWith(u8, doc.summary, "Keeps named columns"));
    try std.testing.expectEqualStrings("", doc.body);
}
