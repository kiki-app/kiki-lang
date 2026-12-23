//! Stdlib and module doc extraction types used by workspace and IDE lookup.

const std = @import("std");
const cell_mod = @import("cell.zig");
const module_mod = @import("module.zig");
const symbol_table = @import("../base/symbol_table.zig");

pub const CompletionKind = enum { local, column, def, native, std, namespace };

pub const StdDoc = struct {
    symbol: symbol_table.SymbolId,
    summary: []const u8,
    body: []const u8,
    location: cell_mod.CellId,

    pub fn deinit(self: *StdDoc, allocator: std.mem.Allocator) void {
        allocator.free(self.summary);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub const StdModule = struct {
    alias: symbol_table.SymbolId,
    interface: *const module_mod.Interface,
    docs: []const StdDoc = &.{},
    open: bool = false,
};

pub const Prelude = struct {
    interface: *const module_mod.Interface,
    docs: []const StdDoc = &.{},
};

pub const StdAlias = struct {
    alias: symbol_table.SymbolId,
    path: []const u8,
};

pub const SourceCompletion = struct {
    name: []const u8,
    type_text: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
    kind: CompletionKind = .std,
};

pub const LoadedDoc = struct {
    module: module_mod.ModuleId,
    symbol: symbol_table.SymbolId,
    summary: []const u8,
    body: []const u8,
    location: cell_mod.CellId,
};

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub fn end(self: Span) u32 {
        return self.start + self.len;
    }

    pub fn isEmpty(self: Span) bool {
        return self.len == 0;
    }

    pub fn slice(self: Span, text: []const u8) []const u8 {
        return text[self.start .. self.start + self.len];
    }
};

pub const Parts = struct {
    summary: []const u8 = "",
    body: []const u8 = "",
};

fn isBlank(line: []const u8) bool {
    for (line) |c| {
        if (c != ' ' and c != '\t' and c != '\r') return false;
    }
    return true;
}

fn isHeading(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\r')) i += 1;
    return i < line.len and line[i] == '#';
}

fn leadingWs(line: []const u8) u32 {
    var i: u32 = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\r')) i += 1;
    return i;
}

fn trimmedLen(line: []const u8) u32 {
    var i: u32 = @intCast(line.len);
    while (i > 0 and (line[i - 1] == ' ' or line[i - 1] == '\t' or line[i - 1] == '\r')) i -= 1;
    return i;
}

pub fn docstring(prose: []const u8) Span {
    var last_run: Span = .{};
    var run_active = false;
    var last_was_heading = false;
    var it = std.mem.splitScalar(u8, prose, '\n');
    while (it.next()) |line| {
        const offset: u32 = @intCast(@intFromPtr(line.ptr) - @intFromPtr(prose.ptr));
        if (isBlank(line)) {
            run_active = false;
            continue;
        }
        if (isHeading(line)) {
            run_active = false;
            last_was_heading = true;
            continue;
        }
        last_was_heading = false;
        if (!run_active) {
            run_active = true;
            last_run.start = offset + leadingWs(line);
        }
        last_run.len = offset + trimmedLen(line) - last_run.start;
    }
    if (last_was_heading) return .{};
    return last_run;
}

pub fn split(doc: []const u8) Parts {
    const text = std.mem.trim(u8, doc, " \t\r\n");
    if (text.len == 0) return .{};
    const nl = std.mem.findScalar(u8, text, '\n') orelse return .{ .summary = text };
    return .{
        .summary = std.mem.trim(u8, text[0..nl], " \t\r"),
        .body = std.mem.trim(u8, text[nl + 1 ..], " \t\r\n"),
    };
}

test "docstring is the last paragraph above a def" {
    const span = docstring("intro narrative\n\nConvert celsius to fahrenheit.\n");
    try std.testing.expectEqualStrings("Convert celsius to fahrenheit.", span.slice("intro narrative\n\nConvert celsius to fahrenheit.\n"));
}

test "docstring keeps a multi-line paragraph together" {
    const prose = "Convert c\nto fahrenheit.\n";
    try std.testing.expectEqualStrings("Convert c\nto fahrenheit.", docstring(prose).slice(prose));
}

test "a heading directly above the def yields no docstring" {
    try std.testing.expect(docstring("## Temperature\n").isEmpty());
    try std.testing.expect(docstring("text\n## Temperature\n").isEmpty());
}

test "a heading caps the paragraph above it" {
    const prose = "## Temperature\nConvert c to f.\n";
    try std.testing.expectEqualStrings("Convert c to f.", docstring(prose).slice(prose));
}

test "leading and trailing whitespace are trimmed" {
    const prose = "   Convert.   \n\n\n";
    try std.testing.expectEqualStrings("Convert.", docstring(prose).slice(prose));
}

test "empty prose yields no docstring" {
    try std.testing.expect(docstring("").isEmpty());
    try std.testing.expect(docstring("\n\n  \n").isEmpty());
}

test "split separates summary from body" {
    const parts = split("Convert celsius.\n\nThe scale is linear.\nDetails follow.");
    try std.testing.expectEqualStrings("Convert celsius.", parts.summary);
    try std.testing.expectEqualStrings("The scale is linear.\nDetails follow.", parts.body);
}

test "split with single line has no body" {
    const parts = split("Just a summary.");
    try std.testing.expectEqualStrings("Just a summary.", parts.summary);
    try std.testing.expectEqualStrings("", parts.body);
}
