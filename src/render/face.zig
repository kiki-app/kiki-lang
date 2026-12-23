//! Cell display policy: whether a cell has an attachment, its default edit/read form, and
//! expectation outcomes.

const std = @import("std");
const cell_mod = @import("../compiler/cell.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const output = @import("output.zig");
const render = @import("kiki_render");
const source_mod = @import("../base/source.zig");
const workspace_mod = @import("../workspace/workspace.zig");

const Artifact = workspace_mod.Artifact;
const Attachment = output.Attachment;
const Cell = cell_mod.Cell;
const Workspace = workspace_mod.Workspace;

/// What a block cell contributes to the page: its source, its result, or both. `hidden` is a
/// line that shows nothing of its own outside the source view, such as a directive.
pub const Form = enum { source, result, both, hidden };

/// Whether the cell's value has an attachment: a face of its own beside or in place of its
/// source. Everything else a page names shows only where a statement places it.
pub fn attaches(source: []const u8, artifact: *const Artifact, cell: Cell) bool {
    if (cell.status != .ok) return false;
    if (!startsBlock(source, cell.span_start)) return false;
    // A definition's value has an attachment only when it is a table literal no statement of the
    // page reads (the data a records page exists for: the literal's grid while editing, its
    // value in the reading view). Everything else a definition names: a scalar, a state, a
    // named source control, a task, a button, a derived table, a view: shows only where a
    // statement places it (`input`, `field`, `row`, etc.).
    if (cell.isDef()) return isTableLiteralCell(artifact, cell) and !shownByStatement(artifact, cell);
    if (cell.kind != .expr) return false;
    // A bare literal statement attaches like any statement: its grid is its face while it is
    // edited (`defaultForm`), and its value is what a reader sees.
    return !(cell.ty == .none or cell.ty == .void);
}

/// What the cell contributes while it is edited, when the author set no `cell` override; never `hidden`. `attachment` is
/// the cell's current attachment, if it has one.
pub fn defaultForm(artifact: *const Artifact, cell: Cell, attachment: ?*const Attachment) Form {
    if (cell.status != .ok) return .both;
    // A table literal's own grid is its face in the editing view; its value attachment stands
    // in only where the source is hidden (the reading view resolves every cell to its result).
    if (isTableLiteralCell(artifact, cell)) return .source;
    if (attachment) |shown| {
        if (shown.hasFace()) return .result;
    }
    if (cell.isDef()) return .source;
    return .both;
}

/// The control the cell's value shows inside its own authored row (`who = Everyone ▾`), or
/// null when the row stays source. An authored `cell = 'both` asks for the source spelled out
/// with its result beside it, as the published page shows it, so the row stays source and the
/// control mounts as the result; a compact row there would show the control twice.
pub fn compactInRow(cell: Cell, attachment: *const Attachment) ?*const render.Flow.Leaf {
    if (cell.context_cell == .both) return null;
    return output.compactRootLeaf(attachment);
}

/// Whether a cell renders in the reading/publish view: every statement, plus an unreferenced
/// table literal definition. State and source-control definitions stay silent and render only
/// where placed with `input` or `field`.
pub fn reads(artifact: *const Artifact, cell: Cell) bool {
    if (!cell.isDef()) return true;
    return isTableLiteralCell(artifact, cell) and !shownByStatement(artifact, cell);
}

/// How an expectation (`=>`, `=> error`, `=> effect`) stands: `passed` or `failed` once its run
/// has settled, `pending` while it has not (stale, running, or blocked on what it reads). A
/// failure also arrives as a diagnostic, which is what explains it; the outcome is what lets a
/// pass show too.
pub const Outcome = enum { pending, passed, failed };

/// The cell's outcome, or null for a cell that is not an expectation. `diagnostics` are the
/// page's stage and runtime diagnostics: `=> error` and `=> effect` pass when one of them, in
/// the cell's span, is the awaited code or effect (`Artifact.expectationSatisfied`).
pub fn outcome(
    workspace: *const Workspace,
    source_file: *const source_mod.Source,
    artifact: *const Artifact,
    diagnostics: []const []const diagnostic.Diagnostic,
    cell: Cell,
) !?Outcome {
    switch (cell.kind) {
        .expr, .splice => return null,
        .expect => {
            if (cell.status != .ok) return .failed;
            return switch (settled(workspace, cell) orelse return .pending) {
                .fresh => .passed,
                else => .failed,
            };
        },
        .expect_error, .expect_effect => {
            // A compile error is settled before any run: it is the awaited error or it is not.
            if (cell.status == .ok and settled(workspace, cell) == null) return .pending;
            const symbols = workspace.diagnosticContext().symbols;
            return if (try artifact.expectationSatisfied(source_file, symbols, diagnostics, cell)) .passed else .failed;
        },
    }
}

/// The cell's run state when its run has settled: committed (`fresh`) or `failed`.
fn settled(workspace: *const Workspace, cell: Cell) ?workspace_mod.CellView.State {
    const view = workspace.cellView(cell.id) orelse return null;
    return switch (view.state) {
        .fresh, .failed => view.state,
        .stale, .running, .blocked => null,
    };
}

/// Whether the cell's block is one table literal, bare (`> |...|`) or bound (`> rooms = |...|`,
/// exported or not). The literal is the page's own data: its grid is the cell's editing
/// surface, and its value shows at the definition unless a statement shows the page's own view
/// of it (`shownByStatement`).
fn isTableLiteralCell(artifact: *const Artifact, cell: Cell) bool {
    const tree = &artifact.parse.tree;
    if (tree.nodeTag(tree.root) != .document) return false;
    for (tree.extras(tree.root)) |child| {
        if (tree.nodeAtom(child) != cell.origin) continue;
        if (tree.nodeTag(child) != .block) return false;
        const children = tree.extras(child);
        if (children.len != 1) return false;
        var node = children[0];
        if (tree.nodeTag(node) == .@"export") node = tree.node(node).@"export"();
        if (tree.nodeTag(node) == .binding) node = tree.node(node).binding().value;
        return tree.nodeTag(node) == .table;
    }
    return false;
}

/// Whether a statement on the page reads this definition. An unreferenced table literal
/// still displays at its own definition line so the page's data stays visible.
fn shownByStatement(artifact: *const Artifact, cell: Cell) bool {
    if (!cell.isDef()) return false;
    const checked = if (artifact.check) |*value| value else return false;
    return std.mem.indexOfScalar(@TypeOf(cell.name), checked.shown_defs.items, cell.name) != null;
}

/// Whether the cell is written as a block (`> ...` at the start of its line), not inside prose.
fn startsBlock(source: []const u8, start: u32) bool {
    var pos: usize = @min(start, source.len);
    while (pos > 0 and source[pos - 1] != '\n') pos -= 1;
    while (pos < source.len and (source[pos] == ' ' or source[pos] == '\t')) pos += 1;
    return pos < source.len and source[pos] == '>';
}
