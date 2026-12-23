//! Reference classification and resolution for backtick spans in prose.
//! Resolves qualified std exports, language forms, and prelude/open-module exports into
//! `path#fragment` targets; document-local defs and file paths are resolved by the caller.

const std = @import("std");
const form_doc = @import("form_doc.zig");
const language_item = @import("../compiler/language_item.zig");
const std_registry = @import("../compiler/std_registry.zig");

pub const Kind = enum { name, path, none };

pub fn classify(text: []const u8) Kind {
    // `./records.ki` and `../index.ki` count from the page's folder, as an import does: the
    // prefix marks a path, and the rest must be shaped like one.
    var rest = text;
    while (std.mem.startsWith(u8, rest, "../")) rest = rest[3..];
    if (rest.len != text.len or std.mem.startsWith(u8, rest, "./")) {
        if (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
        return if (rest.len != 0 and classify(rest) != .none) .path else .none;
    }
    if (text.len == 0) return .none;
    if (!std.ascii.isAlphanumeric(text[0]) and text[0] != '_') return .none;
    if (identifierKind(text)) |kind| return kind;
    return if (isFilePath(text)) .path else .none;
}

/// Names and paths spelled in identifier characters: `fib`, `string.split`, `demo/fast.ki`.
fn identifierKind(text: []const u8) ?Kind {
    if (text.len > 80) return null;
    var has_slash = false;
    var last: u8 = 0;
    for (text) |char| {
        const separator = char == '/' or char == '.';
        if (separator) {
            if (last == '/' or last == '.') return null;
            if (char == '/') has_slash = true;
        } else if (!isIdentChar(char)) {
            return null;
        }
        last = char;
    }
    if (last == '/' or last == '.') return null;
    if (has_slash) return .path;
    if (fileExtension(text) != null) return .path;
    return .name;
}

/// A workspace file named as people name files: segments may hold spaces and punctuation
/// (`invoices/March 2026 (final).pdf`). Only the shape is judged here; the caller resolves the
/// path against the workspace exactly, so prose that merely looks like a path stays plain code.
fn isFilePath(text: []const u8) bool {
    if (text.len > max_path_len) return false;
    var segments = std.mem.splitScalar(u8, text, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return false;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
        if (std.ascii.isWhitespace(segment[0]) or std.ascii.isWhitespace(segment[segment.len - 1])) return false;
        for (segment) |char| if (char < 0x20 or char == 0x7f or char == '`') return false;
    }
    return std.mem.findScalar(u8, text, '/') != null or fileExtension(text) != null;
}

const max_path_len = 255;

/// The extension when the text ends like a file name (`bar.csv`), gating rootless paths.
fn fileExtension(text: []const u8) ?[]const u8 {
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return null;
    const ext = text[dot + 1 ..];
    const known = [_][]const u8{
        "ki",  "csv",  "tsv", "txt", "md",   "json", "png",  "jpg", "jpeg",
        "gif", "webp", "svg", "pdf", "xlsx", "xls",  "docx",
    };
    for (known) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return ext;
    }
    return null;
}

/// `alias.member` against the std modules: the alias must be a std module and the member one of
/// its exports, giving `std/<module>.ki#<member>`.
pub fn resolveQualified(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const dot = std.mem.findScalar(u8, name, '.') orelse return null;
    const alias = name[0..dot];
    const member = name[dot + 1 ..];
    if (std.mem.findScalar(u8, member, '.') != null) return null;
    for (&std_registry.std_modules) |spec| {
        if (!std.mem.eql(u8, spec.alias, alias)) continue;
        if (!sourceExports(spec.source, member)) return null;
        return try allocator.print("{s}.ki#{s}", .{ spec.path, member });
    }
    return null;
}

/// A compiler-owned language item: `select` -> `doc/query.ki#select`,
/// `chart.bar` -> `doc/chart.ki#bar`.
pub fn resolveForm(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const item = language_item.findReference(name) orelse return null;
    const doc = form_doc.findItem(item) orelse return null;
    return try allocator.print("{s}#{s}", .{ doc.chapter, item.doc.anchor });
}

/// A bare name exported by the prelude, an open std module, or a selectively promoted module
/// export (`length`, `bold`, `range`).
pub fn resolveUnqualified(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    if (sourceExports(std_registry.std_prelude_source, name)) {
        return try allocator.print("std/prelude.ki#{s}", .{name});
    }
    for (&std_registry.std_modules) |spec| {
        if (!spec.exposesUnqualified(name)) continue;
        if (!sourceExports(spec.source, name)) continue;
        return try allocator.print("{s}.ki#{s}", .{ spec.path, name });
    }
    return null;
}

pub const ExportDoc = struct {
    summary: []const u8,
    body: []const u8,
};

/// The docstring of an std export resolved from a `std/<module>.ki#<name>` target: the paragraph
/// of prose directly above the export line, split like a def docstring. Slices the embedded
/// source, so the result is static.
pub fn exportDocForTarget(target: []const u8) ?ExportDoc {
    const hash = std.mem.findScalar(u8, target, '#') orelse return null;
    const path = target[0..hash];
    const name = target[hash + 1 ..];
    const source = blk: {
        if (std.mem.eql(u8, path, "std/prelude.ki")) break :blk std_registry.std_prelude_source;
        for (&std_registry.std_modules) |spec| {
            if (path.len == spec.path.len + 3 and std.mem.startsWith(u8, path, spec.path)) break :blk spec.source;
        }
        return null;
    };
    return exportDocInSource(source, name);
}

fn exportDocInSource(source: []const u8, name: []const u8) ?ExportDoc {
    var offset: usize = 0;
    var doc_start: usize = 0;
    var doc_end: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const line_start = offset;
        offset += line.len + 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#' or trimmed[0] == '>') {
            if (trimmed.len != 0 and trimmed[0] == '>' and exportLineNames(trimmed, name)) {
                if (doc_end == 0) return null;
                const text = std.mem.trim(u8, source[doc_start..doc_end], " \t\r\n");
                if (text.len == 0) return null;
                const newline = std.mem.findScalar(u8, text, '\n');
                return .{
                    .summary = if (newline) |n| text[0..n] else text,
                    .body = if (newline) |n| std.mem.trim(u8, text[n + 1 ..], " \t\r\n") else "",
                };
            }
            doc_start = 0;
            doc_end = 0;
            continue;
        }
        if (doc_end == 0) doc_start = line_start;
        doc_end = line_start + line.len;
    }
    return null;
}

fn exportLineNames(trimmed: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "> export ")) return false;
    const rest = trimmed["> export ".len..];
    if (!std.mem.startsWith(u8, rest, name)) return false;
    return rest.len == name.len or rest[name.len] == ' ' or rest[name.len] == '=';
}

fn sourceExports(source: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "> export ")) continue;
        const rest = trimmed["> export ".len..];
        if (!std.mem.startsWith(u8, rest, name)) continue;
        if (rest.len == name.len) return true;
        if (rest[name.len] == ' ' or rest[name.len] == '=') return true;
    }
    return false;
}

fn isIdentChar(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '-' or char == '_';
}

test "classify separates names, paths, and plain code" {
    try std.testing.expectEqual(Kind.name, classify("fib"));
    try std.testing.expectEqual(Kind.name, classify("string.to-upper"));
    try std.testing.expectEqual(Kind.name, classify("type-of"));
    try std.testing.expectEqual(Kind.path, classify("demo/fast.ki"));
    try std.testing.expectEqual(Kind.path, classify("std/io"));
    try std.testing.expectEqual(Kind.path, classify("bar.csv"));
    try std.testing.expectEqual(Kind.none, classify("x + 1"));
    try std.testing.expectEqual(Kind.path, classify("./records.ki"));
    try std.testing.expectEqual(Kind.path, classify("./how/computes.ki"));
    try std.testing.expectEqual(Kind.path, classify("../index.ki"));
    try std.testing.expectEqual(Kind.none, classify("./"));
    try std.testing.expectEqual(Kind.none, classify("./ x + 1"));
    try std.testing.expectEqual(Kind.none, classify("|>"));
    try std.testing.expectEqual(Kind.none, classify("name = expr"));
    try std.testing.expectEqual(Kind.none, classify(""));
    try std.testing.expectEqual(Kind.none, classify("a..b"));
    try std.testing.expectEqual(Kind.none, classify("-Age"));
}

test "classify accepts file paths spelled with spaces and punctuation" {
    try std.testing.expectEqual(Kind.path, classify("invoices/March 2026 (final).pdf"));
    try std.testing.expectEqual(Kind.path, classify("Q3 report.xlsx"));
    try std.testing.expectEqual(Kind.path, classify("notes/meeting, day 2"));
    try std.testing.expectEqual(Kind.none, classify("a / b"));
    try std.testing.expectEqual(Kind.none, classify("x + y"));
    try std.testing.expectEqual(Kind.none, classify("docs/../secret.csv"));
    try std.testing.expectEqual(Kind.none, classify("a//b.csv"));
    try std.testing.expectEqual(Kind.none, classify("tail/"));
}

test "std export docs resolve from a fragment target" {
    const doc = exportDocForTarget("std/string.ki#split").?;
    try std.testing.expect(std.mem.startsWith(u8, doc.summary, "Split a string"));
    try std.testing.expect(exportDocForTarget("std/string.ki#nope") == null);
    const prelude = exportDocForTarget("std/prelude.ki#length").?;
    try std.testing.expect(prelude.summary.len > 0);
}

test "std and form references resolve to fragment targets" {
    const allocator = std.testing.allocator;
    const split = (try resolveQualified(allocator, "string.split")).?;
    defer allocator.free(split);
    try std.testing.expectEqualStrings("std/string.ki#split", split);
    try std.testing.expect((try resolveQualified(allocator, "string.nope")) == null);
    try std.testing.expect((try resolveQualified(allocator, "nosuch.thing")) == null);

    const select = (try resolveForm(allocator, "select")).?;
    defer allocator.free(select);
    try std.testing.expectEqualStrings("doc/query.ki#select", select);
    const bar = (try resolveForm(allocator, "chart.bar")).?;
    defer allocator.free(bar);
    try std.testing.expectEqualStrings("doc/chart.ki#bar", bar);

    const length = (try resolveUnqualified(allocator, "length")).?;
    defer allocator.free(length);
    try std.testing.expectEqualStrings("std/prelude.ki#length", length);
    const bold = (try resolveUnqualified(allocator, "bold")).?;
    defer allocator.free(bold);
    try std.testing.expectEqualStrings("std/ui.ki#bold", bold);
    const range = (try resolveUnqualified(allocator, "range")).?;
    defer allocator.free(range);
    try std.testing.expectEqualStrings("std/list.ki#range", range);
    const abs = (try resolveUnqualified(allocator, "abs")).?;
    defer allocator.free(abs);
    try std.testing.expectEqualStrings("std/math.ki#abs", abs);
    try std.testing.expect((try resolveUnqualified(allocator, "clamp")) == null);
    try std.testing.expect((try resolveUnqualified(allocator, "nosuch")) == null);
}

test "every std export has hover and completion docs" {
    const allocator = std.testing.allocator;
    var registry = try std_registry.Registry.init(allocator, &.{});
    defer registry.deinit();

    for (registry.modules.items) |module| {
        for (module.exports) |item| {
            if (item.summary.len == 0) {
                std.debug.print("missing completion summary for std/{s}.ki#{s}\n", .{ module.alias, item.name });
                return error.MissingStdDoc;
            }
            const target = try std.fmt.allocPrint(allocator, "std/{s}.ki#{s}", .{ module.alias, item.name });
            defer allocator.free(target);
            const doc = exportDocForTarget(target) orelse {
                std.debug.print("missing hover doc for {s}\n", .{target});
                return error.MissingStdDoc;
            };
            try std.testing.expect(doc.summary.len > 0);
        }
    }
}
