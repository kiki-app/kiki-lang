//! Compilation artifact for one Kiki module: stage outputs, cells, interface, imports, docs,
//! and expectation/runtime-diagnostic helpers.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const cell_mod = @import("../compiler/cell.zig");
const check = @import("../compiler/check.zig");
const context_mod = @import("../compiler/context.zig");
const desugar = @import("../compiler/desugar.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const doc_mod = @import("../compiler/doc.zig");
const emit = @import("../compiler/emit.zig");
const lower = @import("../compiler/lower.zig");
const module_mod = @import("../compiler/module.zig");
const parse = @import("../compiler/parse.zig");
const pipeline = @import("../compiler/pipeline.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const type_table = @import("../runtime/type_table.zig");
const vm_mod = @import("../runtime/vm.zig");

pub const ImportRecord = struct {
    module: module_mod.ModuleId,
    hash: u64,
};

pub const ContextDirective = struct {
    span_start: u32,
    span_end: u32,
};

pub fn freeNames(allocator: std.mem.Allocator, names: *std.ArrayList([]u8)) void {
    for (names.items) |name| allocator.free(name);
    names.deinit(allocator);
    names.* = .empty;
}

pub const Artifact = struct {
    module: module_mod.ModuleId = module_mod.none,
    source_version: u64,
    cells: std.ArrayList(cell_mod.Cell) = .empty,
    interface: module_mod.Interface = .{},
    imports: std.ArrayList(ImportRecord) = .empty,
    /// Import names that resolved to no module: a file not there yet, or mounted content the
    /// host is still fetching. Their arrival changes what this module compiles to.
    unresolved_imports: std.ArrayList([]u8) = .empty,
    docs: std.ArrayList(doc_mod.StdDoc) = .empty,
    context: context_mod.Context = .{},
    context_directives: std.ArrayList(ContextDirective) = .empty,

    parse: parse.Output,
    desugar: ?desugar.Output = null,
    check: ?check.Output = null,
    lower: ?lower.Output = null,
    relational: ?pipeline.Output = null,
    emit: ?emit.Output = null,

    pub fn deinit(self: *Artifact, allocator: std.mem.Allocator) void {
        for (self.docs.items) |*doc| doc.deinit(allocator);
        self.docs.deinit(allocator);
        self.context_directives.deinit(allocator);
        self.imports.deinit(allocator);
        freeNames(allocator, &self.unresolved_imports);
        self.interface.deinit(allocator);
        self.cells.deinit(allocator);
        if (self.emit) |*output| output.deinit(allocator);
        if (self.relational) |*stages| stages.deinit(allocator);
        if (self.lower) |*output| output.deinit(allocator);
        if (self.check) |*output| output.deinit(allocator);
        if (self.desugar) |*output| output.deinit(allocator);
        self.parse.deinit();
        self.* = undefined;
    }

    pub fn cellById(self: *const Artifact, id: cell_mod.CellId) ?cell_mod.Cell {
        for (self.cells.items) |cell| {
            if (std.meta.eql(cell.id, id)) return cell;
        }
        return null;
    }

    pub fn stageDiagnostics(self: *const Artifact) [5][]const diagnostic.Diagnostic {
        return .{
            self.parse.diagnostics.items,
            if (self.desugar) |*output| output.diagnostics.items else &.{},
            if (self.check) |*output| output.diagnostics.items else &.{},
            if (self.lower) |*output| output.diagnostics.items else &.{},
            if (self.emit) |*output| output.diagnostics.items else &.{},
        };
    }

    fn diagnosticPosInModule(
        self: *const Artifact,
        source: *const source_mod.Source,
        item: diagnostic.Diagnostic,
    ) !?u32 {
        const range = (try diagnostic.resolveRange(item.location, source, &self.parse.tree)) orelse return null;
        const module = if (range.module != module_mod.none) range.module else item.owner.module;
        if (module != module_mod.none and module != self.module) return null;
        return range.start;
    }

    fn expectationCellAt(self: *const Artifact, pos: u32) ?cell_mod.Cell {
        for (self.cells.items) |cell| {
            if (cell.kind != .expect_error and cell.kind != .expect_effect) continue;
            if (cell.expect_symbol == 0) continue;
            if (cell.containsPos(pos)) return cell;
        }
        return null;
    }

    pub fn diagnosticClaimedByExpectation(
        self: *const Artifact,
        source: *const source_mod.Source,
        item: diagnostic.Diagnostic,
    ) !bool {
        const pos = (try self.diagnosticPosInModule(source, item)) orelse return false;
        return self.expectationCellAt(pos) != null;
    }

    /// True when `item` is accounted for by an `expect_error` / `expect_effect` cell during
    /// `kiki test`: a satisfied expectation claims only diagnostics matching its expected code or
    /// effect (so an unrelated second error in the same cell still fails), while an unsatisfied
    /// expectation claims diagnostics in its span so the runner reports one clear `expected ...,
    /// got ...` failure instead of double-counting.
    pub fn diagnosticClaimedForTest(
        self: *const Artifact,
        source: *const source_mod.Source,
        diagnostic_symbols: *const symbol_table.Table,
        lists: []const []const diagnostic.Diagnostic,
        item: diagnostic.Diagnostic,
    ) !bool {
        const pos = (try self.diagnosticPosInModule(source, item)) orelse return false;
        const cell = self.expectationCellAt(pos) orelse return false;
        if (try self.expectationSatisfied(source, diagnostic_symbols, lists, cell)) {
            return self.diagnosticMatchesExpectation(diagnostic_symbols, item, cell);
        }
        return true;
    }

    pub fn diagnosticMatchesExpectation(
        self: *const Artifact,
        diagnostic_symbols: *const symbol_table.Table,
        item: diagnostic.Diagnostic,
        cell: cell_mod.Cell,
    ) bool {
        if (cell.expect_symbol == 0) return false;
        const expected = self.parse.tree.symbols.name(cell.expect_symbol);
        return switch (cell.kind) {
            .expect_error => blk: {
                const code = std.meta.stringToEnum(@TypeOf(item.code), expected) orelse break :blk false;
                break :blk item.code == code;
            },
            .expect_effect => blk: {
                if (item.code != .unhandled_effect) break :blk false;
                break :blk switch (item.args) {
                    .symbol => |id| std.mem.eql(u8, expected, diagnostic_symbols.name(id)),
                    else => false,
                };
            },
            else => false,
        };
    }

    pub fn firstErrorInCell(
        self: *const Artifact,
        source: *const source_mod.Source,
        lists: []const []const diagnostic.Diagnostic,
        cell: cell_mod.Cell,
    ) !?diagnostic.Diagnostic {
        for (lists) |list| {
            for (list) |item| {
                if (item.severity != .@"error") continue;
                const pos = (try self.diagnosticPosInModule(source, item)) orelse continue;
                if (cell.containsPos(pos)) return item;
            }
        }
        return null;
    }

    pub fn expectationSatisfied(
        self: *const Artifact,
        source: *const source_mod.Source,
        diagnostic_symbols: *const symbol_table.Table,
        lists: []const []const diagnostic.Diagnostic,
        cell: cell_mod.Cell,
    ) !bool {
        if (cell.expect_symbol == 0) return false;
        for (lists) |list| {
            for (list) |item| {
                if (item.severity != .@"error") continue;
                const pos = (try self.diagnosticPosInModule(source, item)) orelse continue;
                if (!cell.containsPos(pos)) continue;
                if (self.diagnosticMatchesExpectation(diagnostic_symbols, item, cell)) return true;
            }
        }
        return false;
    }

    pub fn collectRuntimeDiagnostics(
        self: *const Artifact,
        allocator: std.mem.Allocator,
        scheduler: *const scheduler_mod.Scheduler,
        list: *diagnostic.List,
    ) !void {
        for (self.cells.items) |cell| {
            notes: for (scheduler.cellNotes(@bitCast(cell.id))) |note| {
                const location: diagnostic.Location = .{
                    .module = self.module,
                    .atom = if (note.origin) |bits| @bitCast(bits) else cell.origin,
                };
                const code: diagnostic.Code = switch (note.kind) {
                    .set_aside => .read_lines_set_aside,
                    .columns => .read_columns_found,
                };
                const message = note.message;
                for (list.items) |existing| {
                    if (existing.code == code and std.meta.eql(existing.location, location) and
                        std.mem.eql(u8, existing.message, message)) continue :notes;
                }
                try list.append(allocator, .{
                    .stage = .eval,
                    .severity = if (note.kind == .columns) .info else .warning,
                    .owner = .{ .module = self.module },
                    .code = code,
                    .message = message,
                    .location = location,
                });
            }
            const cell_failure = scheduler.cellFailure(@bitCast(cell.id)) orelse continue;
            const fallback_origin = if (cell_failure.tag == .assert_failed and cell.expect_origin != source_mod.Atom.root)
                cell.expect_origin
            else
                cell.origin;
            const location: diagnostic.Location = .{
                .module = self.module,
                .atom = if (cell_failure.tag == .assert_failed and cell.kind == .expect and cell.expect_origin != source_mod.Atom.root)
                    cell.expect_origin
                else if (cell_failure.origin) |bits|
                    @bitCast(bits)
                else
                    fallback_origin,
            };
            if (cell_failure.tag == .assert_failed) {
                const assert_ty = if (cell.kind == .expect)
                    cell.ty
                else if (cell_failure.origin) |bits|
                    self.expectTypeForOrigin(@bitCast(bits)) orelse cell.ty
                else
                    cell.ty;
                try list.append(allocator, .{
                    .stage = .eval,
                    .severity = .@"error",
                    .owner = .{ .module = self.module },
                    .code = .assert_failed,
                    .args = .{ .value_pair = .{
                        .ty = assert_ty,
                        .expected = cell_failure.payload[0].bits,
                        .got = cell_failure.payload[1].bits,
                    } },
                    .location = location,
                });
                continue;
            }
            if (cell_failure.tag == .unhandled_effect) {
                try list.append(allocator, .{
                    .stage = .eval,
                    .severity = .@"error",
                    .owner = .{ .module = self.module },
                    .code = .unhandled_effect,
                    .args = .{ .symbol = @intCast(cell_failure.payload[0].bits) },
                    .location = location,
                });
                continue;
            }
            if (diagnosticCodeForRuntimeFailure(cell_failure.tag)) |code| {
                try list.append(allocator, .{
                    .stage = .eval,
                    .severity = .@"error",
                    .owner = .{ .module = self.module },
                    .code = code,
                    .message = cell_failure.message,
                    .location = location,
                });
                continue;
            }
            try list.append(allocator, .{
                .stage = .eval,
                .severity = .@"error",
                .owner = .{ .module = self.module },
                .code = .eval_trap,
                .message = cell_failure.description(),
                .location = location,
            });
        }
    }

    fn expectTypeForOrigin(self: *const Artifact, origin: source_mod.Atom) ?type_table.TypeId {
        if (origin == source_mod.Atom.root) return null;
        const checked = if (self.check) |*output| output else return null;
        const tree = &checked.tree;
        for (tree.nodes.items, 0..) |node, idx| {
            if (node.tag != .expect) continue;
            if (tree.nodeOrigin(@intCast(idx)) == origin) return node.ty;
        }
        return null;
    }
};

fn diagnosticCodeForRuntimeFailure(tag: vm_mod.RuntimeError.Tag) ?diagnostic.Code {
    return switch (tag) {
        .read_not_found => .read_not_found,
        .read_invalid_url => .read_invalid_url,
        .read_forbidden => .read_forbidden,
        .read_network_error => .read_network_error,
        .read_failed => .read_failed,
        .csv_error => .csv_error,
        else => null,
    };
}
