//! Compiled page cell metadata, status, and dependency records.

const std = @import("std");

const source = @import("../base/source.zig");
const Atom = source.Atom;
const symbol_table = @import("../base/symbol_table.zig");
const typed = @import("../ir/typed.zig");
const context_mod = @import("context.zig");

pub const CellId = source.CellId;

pub const Dependency = struct {
    cell: CellId,
    reads: CellId,
};

pub const Visibility = enum(u8) {
    private,
    public,
};

pub const CellStatus = enum(u8) {
    ok,
    parse_error,
    check_error,
    lower_error,
};

pub const CellKind = enum(u8) {
    expr,
    /// An inline `\( )` escape inside authored prose. Its value renders through the prose
    /// row's preview spans; unlike a block cell it never governs row visibility or carries a
    /// presentation form of its own.
    splice,
    expect,
    expect_error,
    expect_effect,
};

pub const Cell = struct {
    id: CellId,
    kind: CellKind = .expr,
    origin: Atom = .root,
    span_start: u32 = 0,
    span_end: u32 = 0,
    /// For value expectations, the `=>` token. Cell identity remains anchored to the evaluated
    /// expression, while failures point at the operator that introduced the assertion.
    expect_origin: Atom = .root,
    name: symbol_table.SymbolId = 0,
    /// For expect_error/expect_effect cells: the interned name of the awaited diagnostic code
    /// or effect tag.
    expect_symbol: symbol_table.SymbolId = 0,
    visibility: Visibility = .private,
    status: CellStatus = .ok,
    ty: typed.TypeId = .none,
    doc_start: u32 = 0,
    doc_len: u32 = 0,
    /// Explicit lexical cell presentation at this cell. Null preserves the construct's
    /// inferred editing face; App view supplies its own result default.
    context_cell: ?context_mod.Cell = null,
    /// The day `set today` pins the clock to at this cell; null reads the host clock.
    today: ?i64 = null,

    pub fn isDef(self: Cell) bool {
        return self.name != 0;
    }

    /// Whether a diagnostic resolved to byte pos falls inside this cell.
    pub fn containsPos(self: Cell, pos: u32) bool {
        return pos >= self.span_start and pos <= self.span_end;
    }

    pub fn expectationNoun(self: Cell) ?[]const u8 {
        return switch (self.kind) {
            .expect_error => "error",
            .expect_effect => "effect",
            else => null,
        };
    }
};

test "named cells are defs" {
    const named: Cell = .{ .id = .{ .module = 1 }, .name = 42 };
    const anon: Cell = .{ .id = .{ .module = 1 } };
    try std.testing.expect(named.isDef());
    try std.testing.expect(!anon.isDef());
}
