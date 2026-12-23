//! Stage-neutral diagnostics.

const std = @import("std");

const diagnostic_code = @import("../base/diagnostic_code.zig");
const source_mod = @import("../base/source.zig");
const Atom = source_mod.Atom;
const module_mod = @import("module.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const type_table = @import("../runtime/type_table.zig");
const value_format = @import("../runtime/value_format.zig");

pub const Stage = enum(u8) {
    source,
    parse,
    desugar,
    check,
    lower,
    optimize,
    emit,
    eval,
};

pub const Severity = enum(u8) {
    info,
    warning,
    @"error",
};

pub const Code = diagnostic_code.Code;
pub const Repair = diagnostic_code.Repair;
pub const readColumnsType = diagnostic_code.readColumnsType;

pub const Owner = struct {
    module: module_mod.ModuleId = module_mod.none,
};

pub fn owner(module_val: module_mod.ModuleId) Owner {
    return .{ .module = module_val };
}

/// Pin-points a syntax node or token by the CRDT identity of its anchor char. The root atom
/// means "no location".
pub const Location = packed struct(u128) {
    module: module_mod.ModuleId = module_mod.none,
    atom: Atom = .root,
    /// The diagnostic names an insertion point rather than the token beginning at `atom`.
    /// Missing syntax at a newline/closer uses a point so the boundary token is not blamed.
    point: bool = false,
    _padding: u31 = 0,

    pub const none: Location = .{};
};

pub const ResolvedRange = struct {
    module: module_mod.ModuleId = module_mod.none,
    start: u32 = 0,
    end: u32 = 0,
};

pub const Note = struct {
    message: []const u8,
    location: Location = .none,
};

/// Structured payload rendered after the code's message; static strings and interned ids
/// only, so diagnostics never own allocations.
pub const Args = union(enum) {
    none,
    symbol: symbol_table.SymbolId,
    symbol_hint: struct {
        symbol: symbol_table.SymbolId,
        suggestion: u32,
    },
    symbol_note: struct {
        symbol: symbol_table.SymbolId,
        hint: []const u8,
    },
    token_tag: syntax.TokenTag,
    type_names: struct {
        items: [8]u32 = @splat(0),
        len: u8 = 0,
    },
    ty: type_table.TypeId,
    type_pair: struct { lhs: type_table.TypeId, rhs: type_table.TypeId },
    count_pair: struct { expected: u32, got: u32 },
    value_pair: struct { ty: type_table.TypeId, expected: u64, got: u64 },
};

pub const Context = struct {
    symbols: *const symbol_table.Table,
    types: *const type_table.Table,
};

pub const Diagnostic = struct {
    stage: Stage,
    severity: Severity,
    owner: Owner = .{},
    code: Code = .none,
    message: []const u8 = "",
    args: Args = .none,
    location: Location = .none,
    note: ?Note = null,
    /// Emission-site repair fact when it differs from the code's default: e.g. an invalid
    /// literal that is still a valid prefix (`2024-`) is extend_token rather than revise.
    repair: ?Repair = null,
    /// The unclosed construct's opener, for close_construct repairs.
    opener: Location = .none,

    pub fn displayMessage(self: Diagnostic) []const u8 {
        if (self.message.len > 0) return self.message;
        return diagnostic_code.message(self.code);
    }

    /// The effective repair classification: the emission-site fact, else the code default.
    pub fn repairClass(self: Diagnostic) ?Repair {
        return self.repair orelse diagnostic_code.repair(self.code);
    }
};

pub const List = std.ArrayList(Diagnostic);

/// Resolves a pinned atom to a byte range. The start comes from the live source; the extent
/// is recovered from the token that starts at that position, falling back to a single char.
pub fn resolveRange(
    location: Location,
    source: *const source_mod.Source,
    tree: *const syntax.Tree,
) !?ResolvedRange {
    if (location.atom == Atom.root) return null;
    const pos = (try source.atomToPos(location.atom)) orelse return null;
    if (location.point) {
        return .{
            .module = location.module,
            .start = pos,
            .end = pos,
        };
    }
    const end_pos = tokenEndAt(tree, pos) orelse try fallbackCharEnd(source, pos);
    return .{
        .module = location.module,
        .start = pos,
        .end = end_pos,
    };
}

fn fallbackCharEnd(source: *const source_mod.Source, pos: u32) !u32 {
    const total = try source.len();
    if (pos >= total) return total;
    var first: [1]u8 = undefined;
    const read = try source.read(&first, pos);
    if (read == 0) return total;
    const step: u32 = std.unicode.utf8ByteSequenceLength(first[0]) catch 1;
    return @min(total, pos +| step);
}

fn tokenEndAt(tree: *const syntax.Tree, pos: u32) ?u32 {
    const tokens = tree.tokens.items;
    var lo: usize = 0;
    var hi: usize = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].start < pos) lo = mid + 1 else hi = mid;
    }
    while (lo < tokens.len and tokens[lo].start == pos) : (lo += 1) {
        const len = tokens[lo].len;
        if (len > 0) return pos + len;
    }
    return null;
}

pub fn format(
    diagnostic: Diagnostic,
    ctx: Context,
    source: *const source_mod.Source,
    tree: *const syntax.Tree,
    writer: *std.Io.Writer,
) !void {
    try writer.print("  {s}:{s} module={d} ", .{
        @tagName(diagnostic.stage),
        @tagName(diagnostic.code),
        diagnostic.owner.module,
    });
    try formatLocation(diagnostic.location, source, tree, writer);
    try writer.writeByte(' ');
    try formatMessage(diagnostic, ctx, writer);
    try writer.writeByte('\n');
    if (diagnostic.note) |note| {
        try writer.print("    note: {s} ", .{note.message});
        try formatLocation(note.location, source, tree, writer);
        try writer.writeByte('\n');
    }
}

/// The location-free part of a diagnostic, including severity for terminal and rendered-document
/// surfaces. Structured consumers should use formatDescription and present severity themselves.
pub fn formatMessage(diagnostic: Diagnostic, ctx: Context, writer: *std.Io.Writer) !void {
    try writer.print("{s} ", .{@tagName(diagnostic.severity)});
    try formatDescription(diagnostic, ctx, writer);
}

/// The user-facing diagnostic body without severity. This is the canonical label for structured
/// editor facts, whose severity is carried separately.
pub fn formatDescription(diagnostic: Diagnostic, ctx: Context, writer: *std.Io.Writer) !void {
    try writer.writeAll(diagnostic.displayMessage());
    switch (diagnostic.args) {
        .none => {},
        .symbol => |id| try writer.print(" '{s}'", .{ctx.symbols.name(id)}),
        .symbol_hint => |pair| try writer.print(" '{s}'; did you mean '{s}'?", .{
            ctx.symbols.name(pair.symbol),
            ctx.types.name(pair.suggestion),
        }),
        .symbol_note => |pair| try writer.print(" '{s}'; {s}", .{
            ctx.symbols.name(pair.symbol),
            pair.hint,
        }),
        .token_tag => |tag| try writer.print(": {s}", .{syntax.tokenTagName(tag)}),
        .type_names => |list| {
            const count = @min(list.len, list.items.len);
            if (count > 0) {
                try writer.writeAll(": candidates ");
                for (list.items[0..count], 0..) |id, index| {
                    if (index > 0) try writer.writeAll(", ");
                    try writer.writeAll(ctx.types.name(id));
                }
            }
        },
        .ty => |id| {
            try writer.writeAll(": ");
            try ctx.types.format(id, writer);
        },
        .type_pair => |pair| {
            try writer.writeAll(": ");
            try ctx.types.format(pair.lhs, writer);
            try writer.writeAll(" vs ");
            try ctx.types.format(pair.rhs, writer);
        },
        .count_pair => |pair| try writer.print(": expected {d}, got {d}", .{ pair.expected, pair.got }),
        .value_pair => |pair| {
            try writer.writeAll(": expected ");
            try value_format.formatValue(ctx.types, pair.ty, pair.expected, .utc, writer);
            try writer.writeAll(", got ");
            try value_format.formatValue(ctx.types, pair.ty, pair.got, .utc, writer);
        },
    }
}

pub fn formatLocation(
    location: Location,
    source: *const source_mod.Source,
    tree: *const syntax.Tree,
    writer: *std.Io.Writer,
) !void {
    const range = (try resolveRange(location, source, tree)) orelse return writer.writeAll("@?");
    if (range.end > range.start) {
        try writer.print("@{d}..{d}", .{ range.start, range.end });
    } else {
        try writer.print("@{d}", .{range.start});
    }
}

/// Formats `location` as 1-based `line:col`, or `?` when unresolvable.
pub fn formatLineCol(
    location: Location,
    source: *const source_mod.Source,
    tree: *const syntax.Tree,
    writer: *std.Io.Writer,
) !void {
    _ = tree;
    if (location.atom == Atom.root) return writer.writeAll("?");
    const pos = (try source.atomToPos(location.atom)) orelse return writer.writeAll("?");
    const line = try source.posToLine(pos);
    const line_start = (try source.lineToPos(line)) orelse 0;
    try writer.print("{d}:{d}", .{ line + 1, (pos - line_start) + 1 });
}

/// Standard CLI diagnostic line: `<path>:<line>:<col>: <severity>: <description>\n`.
pub fn formatCliDiagnostic(
    path: []const u8,
    item: Diagnostic,
    ctx: Context,
    source: *const source_mod.Source,
    tree: *const syntax.Tree,
    writer: *std.Io.Writer,
) !void {
    try writer.print("{s}:", .{path});
    try formatLineCol(item.location, source, tree, writer);
    try writer.print(": {s}: ", .{@tagName(item.severity)});
    try formatDescription(item, ctx, writer);
    try writer.writeByte('\n');
}

pub fn formatDiagnosticLists(
    lists: []const []const Diagnostic,
    ctx: Context,
    source: *const source_mod.Source,
    parse_tree: *const syntax.Tree,
    writer: *std.Io.Writer,
) !void {
    const empty = for (lists) |list| {
        if (list.len > 0) break false;
    } else true;
    if (empty) return;

    try writer.writeAll("diagnostics:\n");
    for (lists) |list| {
        for (list) |diagnostic| try format(diagnostic, ctx, source, parse_tree, writer);
    }
}

test "resolveRange skips zero-length tokens and respects UTF-8 boundaries" {
    const allocator = std.testing.allocator;
    var repo = source_mod.MemStore.init(allocator);
    defer repo.deinit();
    const file = try repo.createFile("diag.ki", 0o100644);
    try file.insert(0, "αβ");
    const src = file.asConst();

    var tree = try syntax.Tree.init(allocator);
    defer tree.deinit();
    // Zero-length token at 0 followed by real token of length 2 at 0.
    _ = try tree.addTokenParts(.newline, 0, 0, 0);
    _ = try tree.addTokenParts(.identifier, 0, 2, 0);

    const atom0 = (try src.posToAtom(0)).?;
    const r0 = (try resolveRange(.{ .atom = atom0 }, &src, &tree)).?;
    try std.testing.expectEqual(@as(u32, 0), r0.start);
    try std.testing.expectEqual(@as(u32, 2), r0.end);

    // No token at byte 2 ('β' is 2 bytes): fallback steps full UTF-8 char, not 1 byte.
    const atom2 = (try src.posToAtom(2)).?;
    const r2 = (try resolveRange(.{ .atom = atom2 }, &src, &tree)).?;
    try std.testing.expectEqual(@as(u32, 2), r2.start);
    try std.testing.expectEqual(@as(u32, 4), r2.end);
}
