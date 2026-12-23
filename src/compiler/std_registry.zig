//! Embedded std/host module registry: specs, embedded sources, and parsed export metadata.
//! Returned slices borrow from the embedded std sources or caller-owned host module sources,
//! which must outlive the `Registry`.

const std = @import("std");
const parse = @import("parse.zig");
const diagnostic = @import("diagnostic.zig");
const doc_mod = @import("doc.zig");
const syntax = @import("../ir/syntax.zig");

pub const prelude_path = "std/prelude";
pub const prelude_native_module = "prelude";

pub const std_prelude_source = @embedFile("std/prelude.ki");

pub const StdModuleSpec = struct {
    path: []const u8,
    alias: []const u8,
    source: []const u8,
    /// Open modules expose their exports unqualified (shadowed by locals, defs, and prelude),
    /// e.g. `bold` alongside `ui.bold`.
    open: bool = false,
    /// Exports added to the unqualified namespace without opening the whole module
    /// (for example `list.range`, `math.abs`).
    promoted: []const []const u8 = &.{},
    /// Ambient modules resolve by alias without an `import` (e.g. `string.trim`). Non-ambient
    /// modules require `import "std/..."`; the alias still names them for natives and docs.
    ambient: bool = true,

    pub fn exposesUnqualified(self: StdModuleSpec, name: []const u8) bool {
        if (self.open) return true;
        for (self.promoted) |item| {
            if (std.mem.eql(u8, item, name)) return true;
        }
        return false;
    }
};

pub const std_modules = [_]StdModuleSpec{
    .{ .path = "std/string", .alias = "string", .source = @embedFile("std/string.ki") },
    .{ .path = "std/math", .alias = "math", .source = @embedFile("std/math.ki"), .promoted = &.{ "abs", "min", "max" } },
    .{ .path = "std/list", .alias = "list", .source = @embedFile("std/list.ki"), .promoted = &.{"range"} },
    .{ .path = "std/dict", .alias = "dict", .source = @embedFile("std/dict.ki") },
    .{ .path = "std/option", .alias = "option", .source = @embedFile("std/option.ki") },
    .{ .path = "std/parse", .alias = "parse", .source = @embedFile("std/parse.ki") },
    .{ .path = "std/date", .alias = "date", .source = @embedFile("std/date.ki") },
    .{ .path = "std/time", .alias = "time", .source = @embedFile("std/time.ki") },
    .{ .path = "std/duration", .alias = "duration", .source = @embedFile("std/duration.ki") },
    .{ .path = "std/io", .alias = "io", .source = @embedFile("std/io.ki") },
    .{ .path = "std/files", .alias = "files", .source = @embedFile("std/files.ki") },
    .{ .path = "std/path", .alias = "path", .source = @embedFile("std/path.ki") },
    .{ .path = "std/table", .alias = "table", .source = @embedFile("std/table.ki"), .promoted = &.{"label"} },
    .{ .path = "std/format", .alias = "format", .source = @embedFile("std/format.ki") },
    .{ .path = "std/ui", .alias = "ui", .source = @embedFile("std/ui.ki"), .open = true },
    .{ .path = "std/schedule", .alias = "schedule", .source = @embedFile("std/schedule.ki"), .ambient = false },
    .{ .path = "std/random", .alias = "random", .source = @embedFile("std/random.ki"), .ambient = false },
    .{ .path = "std/finance", .alias = "finance", .source = @embedFile("std/finance.ki"), .ambient = false },
};

/// The embedded literate source of a std module by alias (or "prelude"). Null for other names.
pub fn stdModuleSource(alias: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, alias, prelude_native_module)) return std_prelude_source;
    for (std_modules) |module| {
        if (std.mem.eql(u8, module.alias, alias)) return module.source;
    }
    return null;
}

pub const Export = struct {
    name: []const u8,
    /// The declared native signature text (after the `:`), empty for non-native exports.
    signature: []const u8,
    /// The prose line directly above the export's block, empty when separated by a blank line.
    summary: []const u8,
};

pub const Module = struct {
    alias: []const u8,
    exports: []const Export,
    owned: bool = false,

    pub fn find(self: *const Module, name: []const u8) ?Export {
        for (self.exports) |item| {
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return null;
    }
};

/// Pre-indexed built-in std modules (prelude + `std_modules`), scanned at comptime so
/// `Registry.init` does zero parsing or heap allocation for built-in stdlib sources.
const builtin_prelude: Module = .{
    .alias = prelude_native_module,
    .exports = indexEmbeddedExports(std_prelude_source),
};

const builtin_std_modules: [std_modules.len]Module = blk: {
    var out: [std_modules.len]Module = undefined;
    for (std_modules, 0..) |spec, i| {
        out[i] = .{
            .alias = spec.alias,
            .exports = indexEmbeddedExports(spec.source),
        };
    }
    break :blk out;
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayList(Module) = .empty,

    /// Builds the registry over the prelude, the built-in std modules, and any host modules.
    /// Host modules add first so an alias collision resolves to the host's module, matching the
    /// workspace's spec resolution order.
    pub fn init(allocator: std.mem.Allocator, host_modules: []const StdModuleSpec) !Registry {
        var registry: Registry = .{ .allocator = allocator };
        errdefer registry.deinit();
        try registry.modules.ensureTotalCapacity(allocator, 1 + host_modules.len + builtin_std_modules.len);
        registry.modules.appendAssumeCapacity(builtin_prelude);
        for (host_modules) |spec| try registry.add(spec.alias, spec.source);
        for (builtin_std_modules) |builtin_mod| {
            if (registry.module(builtin_mod.alias) != null) continue;
            try registry.modules.append(allocator, builtin_mod);
        }
        return registry;
    }

    pub fn deinit(self: *Registry) void {
        for (self.modules.items) |item| {
            if (item.owned) self.allocator.free(item.exports);
        }
        self.modules.deinit(self.allocator);
    }

    pub fn module(self: *const Registry, alias: []const u8) ?*const Module {
        for (self.modules.items) |*item| {
            if (std.mem.eql(u8, item.alias, alias)) return item;
        }
        return null;
    }

    pub fn hasExport(self: *const Registry, alias: []const u8, name: []const u8) bool {
        const found = self.module(alias) orelse return false;
        return found.find(name) != null;
    }

    /// Whether any export starts with `prefix`. This is the lazy-load gate for documents
    /// being typed: a half-typed `sh` must load the prelude so completions can offer `show`,
    /// so the gate matches prefixes, not just finished names.
    pub fn hasExportWithPrefix(self: *const Registry, alias: []const u8, prefix: []const u8) bool {
        if (prefix.len == 0) return false;
        const found = self.module(alias) orelse return false;
        for (found.exports) |item| {
            if (std.mem.startsWith(u8, item.name, prefix)) return true;
        }
        return false;
    }

    /// The native signature text of `std/<module>.<name>` (a native registry key), or null
    /// when the module is unknown or the export is not a source native declaration.
    pub fn signatureForNativeKey(self: *const Registry, key: []const u8) ?[]const u8 {
        const prefix = "std/";
        if (!std.mem.startsWith(u8, key, prefix)) return null;
        const rest = key[prefix.len..];
        const dot = std.mem.findScalar(u8, rest, '.') orelse return null;
        const found = self.module(rest[0..dot]) orelse return null;
        const item = found.find(rest[dot + 1 ..]) orelse return null;
        if (item.signature.len == 0) return null;
        return item.signature;
    }

    fn add(self: *Registry, alias: []const u8, source: []const u8) !void {
        const owned = try parseExports(self.allocator, source);
        errdefer self.allocator.free(owned);
        try self.modules.append(self.allocator, .{
            .alias = alias,
            .exports = owned,
            .owned = true,
        });
    }
};

fn parseExports(allocator: std.mem.Allocator, source: []const u8) ![]Export {
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(allocator);
    var tree = try parse.parseRaw(allocator, source, &diagnostics);
    defer tree.deinit();

    var exports: std.ArrayList(Export) = .empty;
    errdefer exports.deinit(allocator);

    const children: []const u32 = if (tree.nodeTag(tree.root) == .document)
        tree.extras(tree.root)
    else
        &.{};
    var previous: ?syntax.NodeId = null;
    for (children) |child| {
        defer previous = child;
        if (tree.nodeTag(child) != .block) continue;
        var first_in_block = true;
        for (tree.extras(child)) |item| {
            if (tree.nodeTag(item) != .@"export") continue;
            const binding_id = tree.node(item).@"export"();
            if (tree.nodeTag(binding_id) != .binding) continue;
            const binding = tree.node(binding_id).binding();
            if (tree.nodeTag(binding.name) != .name) continue;
            const name_span = tree.nodeSpan(binding.name);
            try exports.append(allocator, .{
                .name = source[name_span.start..name_span.end()],
                .signature = nativeSignature(&tree, source, binding.value),
                .summary = if (first_in_block)
                    summaryAbove(&tree, source, previous, child)
                else
                    "",
            });
            first_in_block = false;
        }
    }
    return exports.toOwnedSlice(allocator);
}

/// Comptime scanner for embedded `std/*.ki` modules. Extracts top-level `> export <name> = ...`
/// bindings, their optional `:(...) native` signatures, and the prose summary line immediately
/// above each code block. Verified against `parseExports` by unit tests.
fn indexEmbeddedExports(comptime source: []const u8) []const Export {
    @setEvalBranchQuota(2_000_000);
    comptime var result: []const Export = &.{};
    comptime var pos: usize = 0;
    comptime var prev_prose_line: []const u8 = "";
    comptime var in_code_block = false;
    comptime var block_summary: []const u8 = "";

    inline while (pos < source.len) {
        const line_start = pos;
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const raw_line = source[line_start..nl];
        pos = if (nl < source.len) nl + 1 else source.len;
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");

        if (trimmed.len == 0) {
            in_code_block = false;
            prev_prose_line = "";
            continue;
        }
        if (raw_line[0] == '>') {
            // Every `>` line opens a fresh parser `.block`; only the first block directly after
            // a paragraph inherits `prev_prose_line`.
            in_code_block = true;
            block_summary = prev_prose_line;
            prev_prose_line = "";
            const after_gt = std.mem.trimStart(u8, raw_line[1..], " \t");
            if (std.mem.startsWith(u8, after_gt, "export ")) {
                const rest = std.mem.trimStart(u8, after_gt["export ".len..], " \t");
                if (std.mem.findScalar(u8, rest, '=')) |eq_idx| {
                    const name = std.mem.trim(u8, rest[0..eq_idx], " \t");
                    const rhs = std.mem.trim(u8, rest[eq_idx + 1 ..], " \t\r");
                    const sig = comptimeNativeSig(rhs);
                    result = result ++ &[_]Export{.{
                        .name = name,
                        .signature = sig,
                        .summary = block_summary,
                    }};
                }
            }
            continue;
        }
        if (in_code_block and (raw_line[0] == ' ' or raw_line[0] == '\t')) {
            // Indented continuation line inside a code block.
            continue;
        }
        in_code_block = false;
        if (trimmed[0] == '#') {
            prev_prose_line = "";
        } else if (prev_prose_line.len == 0) {
            prev_prose_line = trimmed;
        }
    }
    return result;
}

fn comptimeNativeSig(comptime rhs: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, rhs, ":")) return "";
    // Strip trailing `// comment` if any, then check for trailing `native` token.
    const no_comment = if (std.mem.find(u8, rhs, "//")) |idx|
        std.mem.trimEnd(u8, rhs[0..idx], " \t\r")
    else
        rhs;
    if (!std.mem.endsWith(u8, no_comment, "native")) return "";
    const before = no_comment[0 .. no_comment.len - "native".len];
    if (before.len == 0 or (before[before.len - 1] != ' ' and before[before.len - 1] != '\t')) return "";
    return std.mem.trim(u8, before[1..], " \t\r");
}

/// The signature text of a `:(...) native` export value: the type annotation's source text
/// after the `:`. Empty for any other value shape.
fn nativeSignature(tree: *const syntax.Tree, source: []const u8, value_id: syntax.NodeId) []const u8 {
    if (tree.nodeTag(value_id) != .group) return "";
    const parts = tree.extras(value_id);
    if (parts.len != 2) return "";
    if (tree.nodeTag(parts[0]) != .type_expr or tree.nodeTag(parts[1]) != .name) return "";
    const marker = tree.nodeSpan(parts[1]);
    if (!std.mem.eql(u8, source[marker.start..marker.end()], "native")) return "";
    // The annotation's source text runs up to the native marker (node spans stop short of a
    // group's closing paren, so slice the source rather than the node span).
    const annotation = tree.nodeSpan(parts[0]);
    if (annotation.start >= marker.start) return "";
    var text = std.mem.trim(u8, source[annotation.start..marker.start], " \t\r");
    if (std.mem.startsWith(u8, text, ":")) text = text[1..];
    return std.mem.trim(u8, text, " \t\r");
}

/// The first prose line of the paragraph directly above the block (no blank line between),
/// used as an export's completion summary (matching `doc.split`). Headings don't summarize.
fn summaryAbove(
    tree: *const syntax.Tree,
    source: []const u8,
    previous: ?syntax.NodeId,
    block: syntax.NodeId,
) []const u8 {
    const para = previous orelse return "";
    if (tree.nodeTag(para) != .paragraph) return "";
    const para_span = tree.nodeSpan(para);
    const block_span = tree.nodeSpan(block);
    if (para_span.end() > block_span.start) return "";
    const gap = source[para_span.end()..block_span.start];
    if (std.mem.count(u8, gap, "\n") > 1) return "";
    const raw = source[para_span.start..para_span.end()];
    const span = doc_mod.docstring(raw);
    if (span.isEmpty()) return "";
    const line = doc_mod.split(span.slice(raw)).summary;
    if (line.len == 0 or line[0] == '#' or line[0] == '>') return "";
    return line;
}

test "registry parses std exports, signatures, and summaries" {
    var registry = try Registry.init(std.testing.allocator, &.{});
    defer registry.deinit();

    try std.testing.expect(registry.hasExport("prelude", "length"));
    try std.testing.expect(!registry.hasExport("prelude", "not-an-export"));
    try std.testing.expect(registry.module("string") != null);
    for (registry.modules.items) |module_entry| {
        // A module of compiler-owned verbs (files) is documentation-only: no source exports.
        if (std.mem.eql(u8, module_entry.alias, "files")) continue;
        try std.testing.expect(module_entry.exports.len > 0);
    }
    for (std_modules) |spec| {
        for (spec.promoted) |name| {
            try std.testing.expect(registry.hasExport(spec.alias, name));
        }
    }
    const signature = registry.signatureForNativeKey("std/prelude.length") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("(fn seq -> int)", signature);
}

test "comptime std index matches full parser across all embedded std modules" {
    const allocator = std.testing.allocator;
    {
        const parsed = try parseExports(allocator, std_prelude_source);
        defer allocator.free(parsed);
        try std.testing.expectEqual(parsed.len, builtin_prelude.exports.len);
        for (parsed, builtin_prelude.exports) |want, got| {
            try std.testing.expectEqualStrings(want.name, got.name);
            try std.testing.expectEqualStrings(want.signature, got.signature);
            try std.testing.expectEqualStrings(want.summary, got.summary);
        }
    }
    for (std_modules, builtin_std_modules) |spec, builtin_mod| {
        const parsed = try parseExports(allocator, spec.source);
        defer allocator.free(parsed);
        try std.testing.expectEqual(parsed.len, builtin_mod.exports.len);
        for (parsed, builtin_mod.exports) |want, got| {
            try std.testing.expectEqualStrings(want.name, got.name);
            try std.testing.expectEqualStrings(want.signature, got.signature);
            try std.testing.expectEqualStrings(want.summary, got.summary);
        }
    }
}
