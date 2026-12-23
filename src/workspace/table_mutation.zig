//! Plans authored table writes as source edits, split into `format` and `place`.
//!
//! - `format` converts a runtime mutation (typed rows, row keys, or patch record) into a
//!   host-neutral `RecordWrite` containing source-formatted cell literals.
//! - `place` validates a `RecordWrite` against parsed Kiki source and produces byte edits
//!   that preserve column alignment (keeping cell text and trailing padding as separate edits).

const std = @import("std");
const source_mod = @import("../base/source.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const parse = @import("../compiler/parse.zig");
const format = @import("../compiler/format.zig");
const syntax = @import("../ir/syntax.zig");
const type_table = @import("../runtime/type_table.zig");
const source_codec = @import("source_codec.zig");
const table_plan = @import("table_plan.zig");
const obj = @import("../runtime/object.zig");
const scheduler = @import("../runtime/scheduler.zig");

pub const Edit = table_plan.Edit;
pub const Plan = table_plan.Plan;
pub const CellEdit = table_plan.CellEdit;
pub const ParsedPage = table_plan.ParsedPage;
pub const applyCellEdit = table_plan.applyCellEdit;
pub const cellEditFromPlan = table_plan.cellEditFromPlan;
pub const apply = table_plan.apply;
pub const bindingName = table_plan.bindingName;

/// A write to a literal table as it travels between format and place. Cell texts are source
/// syntax in the bare-if-legal form; place re-quotes a bare string where the column or the cell
/// is quoted by choice. Owned by its arena.
pub const RecordWrite = struct {
    arena: std.heap.ArenaAllocator,
    file: source_mod.FileId,
    /// The literal's source atom (`TableSource.target`); place finds the literal by it.
    table: source_mod.Atom,
    /// The literal's columns as the writer saw them, each by its position in the header and
    /// its name; a mismatch is stale. A base-table write names every column in order; a cell
    /// edit through a view names the one column it addresses; a delete by row key names none.
    columns: []const ColumnRef,
    op: Op,

    pub const ColumnRef = struct {
        index: u32,
        name: []const u8,
    };

    pub const Op = union(enum) {
        insert: Insert,
        update: Update,
        delete: Delete,
    };

    pub const Insert = struct {
        /// One cell text per column per row; format has already filled a key the row left out.
        rows: []const []const []const u8,
        /// The key column, when the table declares one: place refuses a key another row holds.
        key_column: ?u32,
    };

    pub const Update = struct {
        /// Row anchors (`syntax.Node.Table.rowAnchor`) of the rows to change.
        rows: []const u64,
        /// The same cells written into every row named.
        cells: []const Cell,
    };

    pub const Delete = struct {
        rows: []const u64,
        /// A type annotation per column (`:int`), or empty when unknown, for the header of a
        /// literal emptied by the delete: an unannotated column needs one or the delete refuses.
        column_types: []const []const u8,
    };

    /// One cell of an update, by the name of a column in `columns`.
    pub const Cell = struct {
        column: []const u8,
        text: []const u8,
    };

    pub fn deinit(self: *RecordWrite) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Where insert gets a fresh key for a key column the row left empty: the scheduler's
/// randomness, behind a callback so this module stays free of the runtime.
pub const KeySource = struct {
    context: *anyopaque,
    next: *const fn (context: *anyopaque) anyerror![key_len]u8,
};

pub const key_len = @import("../runtime/key.zig").len;

const CellQuoting = source_codec.CellQuoting;

// Format: runtime values to a RecordWrite.

/// Formats a task-lane mutation of a literal table. Null means the request cannot be satisfied,
/// with `reason` set to the user-facing detail (always a static string): the same contract
/// the files executor's planner keeps.
pub fn formatMutation(
    allocator: std.mem.Allocator,
    types: *const type_table.Table,
    mutation: scheduler.TableMutation,
    keys: ?KeySource,
    reason: *[]const u8,
) !?RecordWrite {
    reason.* = "the table plan rejected an unexpected request shape";
    const source_id = mutation.target.source;
    if (source_id.executor != .literal) return null;
    // Insert needs only the surviving target identity; delete and update revalidate row identity
    // against the full base snapshot, so their target must be the base value.
    switch (mutation.kind) {
        .insert => if (!source_id.hasTarget()) {
            reason.* = "rows can only be added to a table written in the document";
            return null;
        },
        .delete, .update => if (!source_id.isBase()) {
            reason.* = not_base_reason;
            return null;
        },
    }
    var write = try beginWrite(allocator, mutation.target);
    var formatted = false;
    defer if (!formatted) write.deinit();
    const arena = write.arena.allocator();
    write.op = switch (mutation.kind) {
        .insert => .{ .insert = (try formatInsert(arena, types, mutation, keys, reason)) orelse return null },
        .delete => .{ .delete = (try formatDelete(arena, types, mutation, reason)) orelse return null },
        .update => .{ .update = (try formatUpdate(arena, types, mutation, reason)) orelse return null },
    };
    formatted = true;
    return write;
}

/// The host selection lane: a rendered literal table's selected rows arrive as row keys rather
/// than a runtime selector table. `base_row_type` is the base table's row type when the caller
/// holds the base value; without it a request that would empty the table rejects at place,
/// because the emptied literal needs the column types written into its header.
pub fn formatDeleteKeys(
    allocator: std.mem.Allocator,
    types: *const type_table.Table,
    source_id: obj.TableSource,
    keys: []const u64,
    base_row_type: ?type_table.TypeId,
    column_count: usize,
    reason: *[]const u8,
) !?RecordWrite {
    reason.* = "the table plan rejected an unexpected request shape";
    if (source_id.executor != .literal or !source_id.isSelector()) return null;
    var write = RecordWrite{
        .arena = .init(allocator),
        .file = source_id.module,
        .table = @bitCast(source_id.target),
        .columns = &.{},
        .op = undefined,
    };
    errdefer write.deinit();
    const arena = write.arena.allocator();
    write.op = .{ .delete = .{
        .rows = try arena.dupe(u64, keys),
        .column_types = try columnTypes(arena, types, base_row_type, column_count),
    } };
    return write;
}

/// Whether column `column_lineage` (1-based display index) of the literal table at `table_atom`
/// has no explicit type annotation in its header.
pub fn literalColumnUnannotated(
    tree: *const syntax.Tree,
    table_atom: source_mod.Atom,
    column_lineage: u64,
) bool {
    if (column_lineage == 0) return false;
    const node_id = tree.nodeByAtom(table_atom, .table) orelse return false;
    const literal = tree.node(node_id).table(tree);
    const index = column_lineage - 1;
    if (index >= literal.columns.len) return false;
    return tree.node(literal.columns[@intCast(index)]).column().annotation == syntax.missing_node;
}

/// A single cell from a host-submitted scalar: the grid's cell edit. `column_lineage` is the
/// literal column the view's column descends from (one-based; zero is a computed column and
/// not writable), and `column_name` the name the writer saw for it.
pub fn formatCellEdit(
    allocator: std.mem.Allocator,
    types: *const type_table.Table,
    source_id: obj.TableSource,
    row_key: u64,
    column_lineage: u64,
    column_name: []const u8,
    ty: type_table.TypeId,
    value: source_codec.LiteralCellValue,
) !?RecordWrite {
    if (!source_id.isSelector() or column_lineage == 0 or column_lineage > std.math.maxInt(u32)) return null;
    var write = RecordWrite{
        .arena = .init(allocator),
        .file = source_id.module,
        .table = @bitCast(source_id.target),
        .columns = &.{},
        .op = undefined,
    };
    var formatted = false;
    defer if (!formatted) write.deinit();
    const arena = write.arena.allocator();
    const name = try arena.dupe(u8, column_name);
    const columns = try arena.alloc(RecordWrite.ColumnRef, 1);
    columns[0] = .{ .index = @intCast(column_lineage - 1), .name = name };
    write.columns = columns;
    var text: std.Io.Writer.Allocating = .init(arena);
    if (!try source_codec.formatLiteralCellValue(types, ty, value, .table_cell, .bare_if_legal, &text.writer)) return null;
    const rows = try arena.alloc(u64, 1);
    rows[0] = row_key;
    const cells = try arena.alloc(RecordWrite.Cell, 1);
    cells[0] = .{ .column = name, .text = text.written() };
    write.op = .{ .update = .{ .rows = rows, .cells = cells } };
    formatted = true;
    return write;
}

/// A write against the base table: every header column, in order.
fn beginWrite(allocator: std.mem.Allocator, target: *obj.Table) !RecordWrite {
    var write = RecordWrite{
        .arena = .init(allocator),
        .file = target.source.module,
        .table = @bitCast(target.source.target),
        .columns = &.{},
        .op = undefined,
    };
    errdefer write.deinit();
    const arena = write.arena.allocator();
    const columns = try arena.alloc(RecordWrite.ColumnRef, target.schema.fields_len);
    for (columns, 0..) |*column, display| {
        column.* = .{
            .index = @intCast(display),
            .name = try arena.dupe(u8, target.schema.fieldName(target.schema.displaySlot(display))),
        };
    }
    write.columns = columns;
    return write;
}

fn columnTypes(arena: std.mem.Allocator, types: *const type_table.Table, row_type: ?type_table.TypeId, count: usize) ![]const []const u8 {
    const out = try arena.alloc([]const u8, count);
    @memset(out, "");
    const ty = row_type orelse return out;
    const fields = types.get(ty).record.fields;
    for (out, 0..) |*annotation, display| {
        if (display >= fields.len) break;
        var text: std.Io.Writer.Allocating = .init(arena);
        try types.format(fields[display].ty, &text.writer);
        annotation.* = text.written();
    }
    return out;
}

/// Each literal column is filled by the incoming field of the same name, typed by the insert
/// row. A column the incoming rows do not carry is a key column the row left out (the first
/// per-field write fact: a fresh key is written) or a mistake the plan rejects.
const InsertColumn = struct { name: []const u8, is_key: bool, ty: type_table.TypeId };

fn insertColumns(arena: std.mem.Allocator, types: *const type_table.Table, mutation: scheduler.TableMutation, reason: *[]const u8) !?[]InsertColumn {
    const target = mutation.target;
    const row_fields = types.get(mutation.row_type).record.fields;
    const columns = try arena.alloc(InsertColumn, target.schema.fields_len);
    for (columns, 0..) |*out, display| {
        const slot = target.schema.displaySlot(display);
        const name = target.schema.fieldName(slot);
        out.* = .{
            .name = name,
            .is_key = target.columnIsKey(slot),
            .ty = for (row_fields) |field| {
                if (std.mem.eql(u8, types.name(field.name), name)) break field.ty;
            } else {
                reason.* = "the table has a column the insert row type does not";
                return null;
            },
        };
    }
    return columns;
}

fn formatInsert(
    arena: std.mem.Allocator,
    types: *const type_table.Table,
    mutation: scheduler.TableMutation,
    keys: ?KeySource,
    reason: *[]const u8,
) !?RecordWrite.Insert {
    reason.* = "the rows to add are not a table or a list of records";
    const columns = (try insertColumns(arena, types, mutation, reason)) orelse return null;
    var key_column: ?u32 = null;
    for (columns, 0..) |column, index| if (column.is_key) {
        key_column = @intCast(index);
    };
    const incoming = table_plan.RowSequence.init(mutation.rows) orelse return null;
    var rows: std.ArrayList([]const []const u8) = .empty;
    var cell_text: std.Io.Writer.Allocating = .init(arena);
    for (0..incoming.len()) |row| {
        const cells = try arena.alloc([]const u8, columns.len);
        for (columns, cells) |column, *cell| {
            cell_text.clearRetainingCapacity();
            const text: ?[]const u8 = switch (try incoming.formatField(types, column.ty, row, column.name, .bare_if_legal, &cell_text.writer)) {
                .present => cell_text.written(),
                .absent => null,
                .invalid_row => return null,
            };
            cell.* = (try cellOrKey(arena, text, column, keys, reason)) orelse return null;
        }
        try rows.append(arena, cells);
    }
    return .{ .rows = try rows.toOwnedSlice(arena), .key_column = key_column };
}

/// A cell's text; a key column the row left out (or left null) gets a fresh key, and any other
/// column left out rejects the write, since the table's own facts, not the row's, say what may
/// be omitted.
fn cellOrKey(
    arena: std.mem.Allocator,
    cell: ?[]const u8,
    column: InsertColumn,
    keys: ?KeySource,
    reason: *[]const u8,
) !?[]const u8 {
    const left_out = cell == null or std.mem.eql(u8, cell.?, "_");
    if (column.is_key and left_out) {
        const source = keys orelse {
            reason.* = "the row leaves its key empty and this host has no randomness to make one";
            return null;
        };
        const key = source.next(source.context) catch {
            reason.* = "the row leaves its key empty and this host has no randomness to make one";
            return null;
        };
        return try arena.dupe(u8, &key);
    }
    const text = cell orelse {
        reason.* = "the row leaves out a column that is not a key";
        return null;
    };
    return try arena.dupe(u8, text);
}

/// The selected rows' anchors. Selector rules: unambiguous row identity from the same target.
fn selectedAnchors(arena: std.mem.Allocator, mutation: scheduler.TableMutation, reason: *[]const u8) !?[]const u64 {
    reason.* = foreign_rows_reason;
    if (mutation.rows.type_tag != .table) return null;
    const selected: *obj.Table = @ptrCast(@alignCast(mutation.rows));
    if (!selected.source.isSelector() or !selected.source.sameTarget(mutation.target.source)) return null;
    const anchors = try arena.alloc(u64, selected.row_count);
    for (anchors, 0..) |*anchor, row| {
        anchor.* = selected.rowKey(row);
    }
    return anchors;
}

fn formatDelete(
    arena: std.mem.Allocator,
    types: *const type_table.Table,
    mutation: scheduler.TableMutation,
    reason: *[]const u8,
) !?RecordWrite.Delete {
    const rows = (try selectedAnchors(arena, mutation, reason)) orelse return null;
    return .{
        .rows = rows,
        .column_types = try columnTypes(arena, types, mutation.row_type, mutation.target.schema.fields_len),
    };
}

/// One closed partial record broadcast over the selected rows.
fn formatUpdate(
    arena: std.mem.Allocator,
    types: *const type_table.Table,
    mutation: scheduler.TableMutation,
    reason: *[]const u8,
) !?RecordWrite.Update {
    const rows = (try selectedAnchors(arena, mutation, reason)) orelse return null;
    const patch = mutation.patch orelse return null;
    const row_fields = types.get(mutation.row_type).record.fields;
    const cells = try arena.alloc(RecordWrite.Cell, patch.schema.fields_len);
    reason.* = "the update names a column the table does not have";
    for (cells, 0..) |*cell, index| {
        const name = patch.schema.fieldName(index);
        const ty = for (row_fields) |field| {
            if (std.mem.eql(u8, types.name(field.name), name)) break field.ty;
        } else return null;
        var text: std.Io.Writer.Allocating = .init(arena);
        try source_codec.formatSourceCell(types, ty, patch.valuesPtr()[index].bits, .bare_if_legal, &text.writer);
        cell.* = .{ .column = try arena.dupe(u8, name), .text = text.written() };
    }
    return .{ .rows = rows, .cells = cells };
}

// Place: a RecordWrite against current source.

pub const stale_reason = "the table changed since these rows were read";
pub const not_a_row_reason = "a selected row is no longer in the table";
pub const not_a_cell_reason = "a cell holds something other than a value";
pub const duplicate_key_reason = "another row already has that key";
const not_base_reason = "the target must be the table itself, not a filtered or reshaped view of it";
const foreign_rows_reason = "the selected rows do not come from the target table";

pub fn placeIn(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    write: *const RecordWrite,
    reason: *[]const u8,
) !?Plan {
    if (page.has_errors) {
        reason.* = "the document holding the table has syntax errors";
        return null;
    }
    const tree = page.tree();
    reason.* = stale_reason;
    const node_id = tree.nodeByAtom(write.table, .table) orelse return null;
    const literal = tree.node(node_id).table(tree);
    if (literal.column_count == 0 or !headerMatches(tree, literal, write.columns)) return null;
    var placer: Placer = .{
        .allocator = allocator,
        .tree = tree,
        .node_id = node_id,
        .literal = literal,
        .bytes = page.bytes,
        .rows = try tableRows(allocator, literal),
    };
    defer allocator.free(placer.rows);
    const edits = switch (write.op) {
        .insert => |*insert| try placer.insert(insert, reason),
        .delete => |*delete| try placer.delete(delete, reason),
        .update => |*update| try placer.update(write.columns, update, reason),
    } orelse return null;
    return .{ .file = write.file, .edits = edits };
}

/// Resolves a write against the file's current text and yields its edits. Null with `reason`
/// (a static string) when the write cannot be placed.
pub fn place(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    write: *const RecordWrite,
    reason: *[]const u8,
) !?Plan {
    var page = try ParsedPage.open(allocator, repo, write.file, null);
    defer page.deinit();
    return placeIn(allocator, &page, write, reason);
}

/// Plans a write to the one cell of a table literal that `atom` names: how a control seated in
/// the table's own text addresses its cell.
pub fn placeCellAt(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    types: *const type_table.Table,
    atom: source_mod.Atom,
    ty: type_table.TypeId,
    value: source_codec.LiteralCellValue,
) !?Plan {
    if (page.has_errors) return null;
    const tree = page.tree();
    const cell = table_plan.literalCellNodeByAtom(tree, atom, true) orelse return null;
    for (tree.nodes.items, 0..) |node, index| {
        if (node.tag != .table) continue;
        const literal = node.table(tree);
        const at = std.mem.findScalar(syntax.NodeId, literal.cells, cell) orelse continue;
        var placer: Placer = .{
            .allocator = allocator,
            .tree = tree,
            .node_id = @intCast(index),
            .literal = literal,
            .bytes = page.bytes,
            .rows = try tableRows(allocator, literal),
        };
        defer allocator.free(placer.rows);
        const row = for (placer.rows) |row| {
            if (at >= row.first and at < row.first + row.len) break row;
        } else return null;
        if (!row.fits(literal.column_count)) return null;
        const column = at - row.first;
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        if (!try source_codec.formatLiteralCellValue(types, ty, value, .table_cell, .bare_if_legal, &text.writer)) return null;
        const name = tree.symbols.name(tree.node(literal.columns[column]).column().name);
        if (!try cellsAreValues(allocator, &.{name}, &.{&.{text.written()}})) return null;
        var edits: std.ArrayList(Edit) = .empty;
        errdefer {
            for (edits.items) |edit| allocator.free(edit.replacement);
            edits.deinit(allocator);
        }
        try placer.writeCell(row, column, text.written(), &edits);
        return .{ .file = page.source.id, .edits = try edits.toOwnedSlice(allocator) };
    }
    return null;
}

fn headerMatches(tree: *const parse.Tree, literal: syntax.Node.Table, columns: []const RecordWrite.ColumnRef) bool {
    for (columns) |column| {
        if (column.index >= literal.column_count) return false;
        const column_node = literal.columns[column.index];
        if (!std.mem.eql(u8, tree.symbols.name(tree.node(column_node).column().name), column.name)) return false;
    }
    return true;
}

/// One source row of a literal: where its cells start, how many it has (a row that does not
/// fill the header is set aside by the checker and has no runtime key, but still occupies
/// source), whether it sits on a line of its own below the header (so its cells are laid out
/// in columns and it owns the line break before it) and its anchor, the handle runtime row
/// keys carry (syntax.Node.Table.rowAnchor).
pub const Row = struct {
    first: usize,
    len: usize,
    own_line: bool,
    anchor: u64,

    fn fits(self: Row, column_count: usize) bool {
        return self.len == column_count;
    }
};

pub fn tableRows(allocator: std.mem.Allocator, literal: syntax.Node.Table) ![]Row {
    const rows = try allocator.alloc(Row, literal.rowCount());
    var first: usize = 0;
    for (rows, literal.row_counts, 0..) |*row, len, index| {
        row.* = .{ .first = first, .len = len, .own_line = literal.onOwnLine(index), .anchor = literal.rowAnchor(index) };
        first += len;
    }
    return rows;
}

fn rowForKey(rows: []const Row, key: u64) ?usize {
    for (rows, 0..) |row, index| if (row.anchor == key) return index;
    return null;
}

/// The parsed literal and the helpers that read it, shared by the three placements.
const Placer = struct {
    allocator: std.mem.Allocator,
    tree: *const parse.Tree,
    node_id: syntax.NodeId,
    literal: syntax.Node.Table,
    bytes: []const u8,
    rows: []const Row,

    fn cellText(self: *const Placer, row: Row, column: usize) []const u8 {
        const span = self.tree.nodeSpan(self.literal.cells[row.first + column]);
        return self.bytes[span.start .. span.start + span.len];
    }

    /// Whether the author quoted a string cell they did not have to: the quotes are a choice
    /// the column keeps. A string that needs its quotes (a space, a hyphen) says nothing about
    /// the column.
    fn quotedByChoice(self: *const Placer, cell: syntax.NodeId) bool {
        const node = self.tree.node(cell);
        if (node.tag != .literal or node.literalKind() != .string) return false;
        const span = self.tree.nodeSpan(cell);
        if (span.len < 2) return false;
        return source_codec.isBareword(self.bytes[span.start + 1 .. span.start + span.len - 1]);
    }

    /// How strings are written into a column: quoted when any of its cells is quoted by choice.
    fn columnQuoting(self: *const Placer, column: usize) CellQuoting {
        for (self.rows) |row| {
            if (column >= row.len) continue;
            if (self.quotedByChoice(self.literal.cells[row.first + column])) return .quoted;
        }
        return .bare_if_legal;
    }

    /// How a string replacing one cell is written: as the cell was, else as its column is.
    fn cellQuoting(self: *const Placer, row: Row, column: usize) CellQuoting {
        const node = self.tree.node(self.literal.cells[row.first + column]);
        if (node.tag == .literal and node.literalKind() == .string) return .quoted;
        return self.columnQuoting(column);
    }

    /// A cell text as the column writes it: a bare string gets its quotes where the column
    /// or the cell is quoted by choice. Only barewords are ever re-quoted, so nothing needs
    /// escaping and no other literal is touched.
    fn quoted(self: *const Placer, text: []const u8, quoting: CellQuoting) ![]u8 {
        if (quoting == .quoted and source_codec.isBareword(text)) {
            return std.mem.concat(self.allocator, u8, &.{ "\"", text, "\"" });
        }
        return self.allocator.dupe(u8, text);
    }

    fn columnNames(self: *const Placer) ![]const []const u8 {
        const names = try self.allocator.alloc([]const u8, self.literal.column_count);
        for (names, self.literal.columns) |*name, column_node| {
            name.* = self.tree.symbols.name(self.tree.node(column_node).column().name);
        }
        return names;
    }

    fn insert(self: *Placer, write: *const RecordWrite.Insert, reason: *[]const u8) !?[]Edit {
        reason.* = not_a_cell_reason;
        for (write.rows) |row| {
            if (row.len != self.literal.column_count) return null;
        }
        const names = try self.columnNames();
        defer self.allocator.free(names);
        if (!try cellsAreValues(self.allocator, names, write.rows)) return null;
        if (write.key_column) |key| {
            reason.* = duplicate_key_reason;
            if (key >= self.literal.column_count) return null;
            for (write.rows, 0..) |row, index| {
                for (self.rows) |existing| {
                    if (existing.fits(self.literal.column_count) and std.mem.eql(u8, self.cellText(existing, key), row[key])) return null;
                }
                for (write.rows[0..index]) |earlier| {
                    if (std.mem.eql(u8, earlier[key], row[key])) return null;
                }
            }
        }
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        var layout = try RowLayout.of(self.allocator, self.tree, self.literal, self.rows, self.bytes);
        defer layout.deinit(self.allocator);
        for (write.rows) |row| {
            try layout.beginRow(&text.writer);
            for (row, 0..) |cell, column| {
                const quoted_cell = try self.quoted(cell, self.columnQuoting(column));
                defer self.allocator.free(quoted_cell);
                try layout.writeCell(&text.writer, column, quoted_cell);
            }
        }
        if (text.written().len == 0) return try self.allocator.alloc(Edit, 0);
        const edits = try self.allocator.alloc(Edit, 1);
        errdefer self.allocator.free(edits);
        edits[0] = .{
            .start = self.tree.nodeEnd(self.node_id),
            .end = self.tree.nodeEnd(self.node_id),
            .replacement = try self.allocator.dupe(u8, text.written()),
        };
        return edits;
    }

    fn delete(self: *Placer, write: *const RecordWrite.Delete, reason: *[]const u8) !?[]Edit {
        reason.* = not_a_row_reason;
        const row_count = self.rows.len;
        const remove = try self.allocator.alloc(bool, row_count);
        defer self.allocator.free(remove);
        @memset(remove, false);
        for (write.rows) |key| {
            remove[rowForKey(self.rows, key) orelse return null] = true;
        }

        var groups: std.ArrayList(Edit) = .empty;
        errdefer {
            for (groups.items) |edit| self.allocator.free(edit.replacement);
            groups.deinit(self.allocator);
        }
        var removed_count: usize = 0;
        for (remove) |removed| removed_count += @intFromBool(removed);
        if (removed_count == row_count) {
            // An emptied literal keeps its column types in the header, else it would read as
            // an untyped empty table.
            for (self.literal.columns, 0..) |column_node, display| {
                if (self.tree.node(column_node).column().annotation != 0) continue;
                const annotation = if (display < write.column_types.len) write.column_types[display] else "";
                if (annotation.len == 0) {
                    reason.* = "deleting every row needs the table itself, not a view of it";
                    return null;
                }
                try groups.append(self.allocator, .{
                    .start = self.tree.nodeStart(column_node),
                    .end = self.tree.nodeStart(column_node),
                    .replacement = try std.mem.concat(self.allocator, u8, &.{ annotation, " " }),
                });
            }
        }
        var row: usize = 0;
        while (row < row_count) {
            if (!remove[row]) {
                row += 1;
                continue;
            }
            const first = row;
            while (row < row_count and remove[row]) row += 1;
            const last = row;
            // A row owns the source from the end of what precedes it (the header's closing bar
            // or the previous row's last cell) to the end of its last cell: the line break
            // before it, its anchor, goes with it, so the surviving rows close up without a
            // blank line.
            const start = if (first == 0)
                self.headerEnd() orelse {
                    reason.* = stale_reason;
                    return null;
                }
            else
                self.tree.nodeEnd(self.literal.cells[self.rows[first].first - 1]);
            const end = self.tree.nodeEnd(self.literal.cells[self.rows[last - 1].first + self.rows[last - 1].len - 1]);
            try groups.append(self.allocator, .{ .start = start, .end = end, .replacement = try self.allocator.dupe(u8, "") });
        }
        return try groups.toOwnedSlice(self.allocator);
    }

    fn update(self: *Placer, columns: []const RecordWrite.ColumnRef, write: *const RecordWrite.Update, reason: *[]const u8) !?[]Edit {
        // Resolve each cell to its literal column through the header the writer saw. An
        // unknown column rejects the whole update.
        reason.* = "the update names a column the table does not have";
        const cell_column = try self.allocator.alloc(usize, write.cells.len);
        defer self.allocator.free(cell_column);
        for (write.cells, cell_column, 0..) |cell, *column, index| {
            column.* = for (columns) |ref| {
                if (std.mem.eql(u8, ref.name, cell.column)) break ref.index;
            } else return null;
            for (cell_column[0..index]) |earlier| if (earlier == column.*) return null;
        }
        // The plan applies its edits from the last to the first, so they go in source order:
        // the literal's column order, whatever order the patch wrote its fields in.
        const order = try self.allocator.alloc(usize, write.cells.len);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, index| slot.* = index;
        std.mem.sort(usize, order, cell_column, struct {
            fn lessThan(by: []const usize, a: usize, b: usize) bool {
                return by[a] < by[b];
            }
        }.lessThan);
        reason.* = not_a_cell_reason;
        const texts = try self.allocator.alloc([]const u8, write.cells.len);
        defer self.allocator.free(texts);
        const names = try self.allocator.alloc([]const u8, write.cells.len);
        defer self.allocator.free(names);
        for (write.cells, texts, names) |cell, *text, *name| {
            text.* = cell.text;
            name.* = cell.column;
        }
        if (!try cellsAreValues(self.allocator, names, &.{texts})) return null;

        reason.* = not_a_row_reason;
        const update_row = try self.allocator.alloc(bool, self.rows.len);
        defer self.allocator.free(update_row);
        @memset(update_row, false);
        for (write.rows) |key| {
            const source_row = rowForKey(self.rows, key) orelse return null;
            if (!self.rows[source_row].fits(self.literal.column_count)) return null;
            update_row[source_row] = true;
        }

        var edits: std.ArrayList(Edit) = .empty;
        errdefer {
            for (edits.items) |edit| self.allocator.free(edit.replacement);
            edits.deinit(self.allocator);
        }
        for (self.rows, update_row) |row, selected| {
            if (!selected) continue;
            for (order) |index| try self.writeCell(row, cell_column[index], write.cells[index].text, &edits);
        }
        return try edits.toOwnedSlice(self.allocator);
    }

    /// The edits that write `text` (a bare-if-legal cell text) into one cell, quoted as the
    /// cell and its column are. Every write to an existing cell ends here.
    fn writeCell(self: *const Placer, row: Row, column: usize, text: []const u8, edits: *std.ArrayList(Edit)) !void {
        const quoted_cell = try self.quoted(text, self.cellQuoting(row, column));
        defer self.allocator.free(quoted_cell);
        const replaced = try self.replaceCell(row, column, quoted_cell);
        try edits.append(self.allocator, replaced.content);
        if (replaced.pad) |pad| try edits.append(self.allocator, pad);
    }

    const CellReplacement = struct { content: Edit, pad: ?Edit };

    /// The edits that put `replacement` in a cell: the content span, and, in a multi-line
    /// table, the whitespace after it when the next cell of the row would otherwise leave its
    /// column. A longer value pushes the next cell right by what it must; a shorter one gives
    /// the difference back as padding. A one-line table has no columns to hold, so its gaps
    /// are left alone.
    fn replaceCell(self: *const Placer, row: Row, column: usize, replacement: []const u8) !CellReplacement {
        const span = self.tree.nodeSpan(self.literal.cells[row.first + column]);
        const cell_end = span.start + span.len;
        const content: Edit = .{
            .start = span.start,
            .end = cell_end,
            .replacement = try self.allocator.dupe(u8, replacement),
        };
        errdefer self.allocator.free(content.replacement);
        if (!row.own_line or column + 1 >= row.len) return .{ .content = content, .pad = null };
        const next_start = self.tree.nodeStart(self.literal.cells[row.first + column + 1]);
        const gap = next_start - cell_end;
        const old_width = format.displayWidth(self.bytes[span.start..cell_end]);
        const new_width = format.displayWidth(replacement);
        const width = old_width + gap;
        const new_gap: u32 = @intCast(@max(1, @as(i64, width) - @as(i64, new_width)));
        if (new_gap == gap) return .{ .content = content, .pad = null };
        const spaces = try self.allocator.alloc(u8, new_gap);
        @memset(spaces, ' ');
        return .{ .content = content, .pad = .{ .start = cell_end, .end = next_start, .replacement = spaces } };
    }

    fn headerEnd(self: *const Placer) ?u32 {
        const search_end = if (self.literal.cells.len > 0) self.tree.nodeStart(self.literal.cells[0]) else self.tree.nodeEnd(self.node_id);
        const start = self.tree.nodeStart(self.node_id);
        const relative = std.mem.findScalarLast(u8, self.bytes[start..search_end], '|') orelse return null;
        return start + @as(u32, @intCast(relative)) + 1;
    }
};

/// Validates that every cell parses as a single literal table cell value with no diagnostics.
/// Uses the parser itself on a scratch table so expressions, line breaks, and comments are
/// rejected without maintaining a second grammar.
pub fn cellsAreValues(allocator: std.mem.Allocator, columns: []const []const u8, rows: []const []const []const u8) !bool {
    if (rows.len == 0) return true;
    for (rows) |row| {
        if (row.len != columns.len) return false;
        for (row) |cell| {
            if (cell.len == 0) return false;
            for (cell) |byte| if (byte == '\n' or byte == '\r') return false;
        }
    }
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("> t = |");
    for (columns, 0..) |name, index| {
        if (index > 0) try text.writer.writeByte(' ');
        // A multi-word column (`In stock`) is quoted, or the header would read as two.
        try type_table.writeName(&text.writer, name);
    }
    try text.writer.writeAll("|");
    for (rows) |row| {
        try text.writer.writeAll("\n       ");
        for (row, 0..) |cell, index| {
            if (index > 0) try text.writer.writeByte(' ');
            try text.writer.writeAll(cell);
        }
    }
    try text.writer.writeByte('\n');

    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(allocator);
    var tree = parse.parseRaw(allocator, text.written(), &diagnostics) catch return false;
    defer tree.deinit();
    if (diagnostics.items.len != 0) return false;
    const node_id = for (tree.nodes.items, 0..) |node, index| {
        if (node.tag == .table) break @as(syntax.NodeId, @intCast(index));
    } else return false;
    const literal = tree.node(node_id).table(&tree);
    if (literal.column_count != columns.len or literal.rowCount() != rows.len) return false;
    for (literal.row_counts) |count| if (count != columns.len) return false;
    for (literal.cells) |cell| {
        if (!table_plan.isLiteralCellNode(&tree, cell, true)) return false;
    }
    return true;
}

/// Where a new row's cells go. A table with rows on their own lines hands down the columns of
/// the first full such row (or of the first such row, as far as it goes); a one-line table, a
/// header without rows included, keeps single spaces on its line.
const RowLayout = struct {
    indent: []const u8,
    /// Byte column of each cell's start, relative to the line start; empty for a one-line table.
    starts: []const u32,
    /// Byte column of the previous cell's end while a row is being written.
    cursor: u32 = 0,

    fn of(allocator: std.mem.Allocator, tree: *const parse.Tree, literal: syntax.Node.Table, rows: []const Row, bytes: []const u8) !RowLayout {
        // A header with no rows yet gets its first rows on lines of their own, each cell under
        // its column's name: how a table is written once it holds data. A one-line table that
        // already has rows keeps its rows on its line.
        if (rows.len == 0) return headerLayout(allocator, tree, literal, bytes);
        if (!literal.hasLineRows()) return .{ .indent = "", .starts = &.{} };
        const line_rows = rows[literal.header_rows..];
        const model: Row = for (line_rows) |row| {
            if (row.fits(literal.column_count)) break row;
        } else line_rows[0];
        const starts = try allocator.alloc(u32, @min(model.len, literal.column_count));
        errdefer allocator.free(starts);
        const line = lineStart(bytes, tree.nodeStart(literal.cells[model.first]));
        const first_start = tree.nodeStart(literal.cells[model.first]);
        for (starts, 0..) |*start, column| {
            start.* = format.displayWidth(bytes[line..tree.nodeStart(literal.cells[model.first + column])]);
        }
        return .{ .indent = try allocator.dupe(u8, bytes[line..first_start]), .starts = starts };
    }

    fn headerLayout(allocator: std.mem.Allocator, tree: *const parse.Tree, literal: syntax.Node.Table, bytes: []const u8) !RowLayout {
        const line = lineStart(bytes, tree.nodeStart(literal.columns[0]));
        const starts = try allocator.alloc(u32, literal.column_count);
        errdefer allocator.free(starts);
        for (starts, literal.columns) |*start, column| {
            start.* = format.displayWidth(bytes[line..tree.nodeStart(column)]);
        }
        const indent = try allocator.alloc(u8, starts[0]);
        @memset(indent, ' ');
        return .{ .indent = indent, .starts = starts };
    }

    fn deinit(self: RowLayout, allocator: std.mem.Allocator) void {
        if (self.starts.len == 0) return;
        allocator.free(self.starts);
        allocator.free(self.indent);
    }

    fn beginRow(self: *RowLayout, writer: *std.Io.Writer) !void {
        if (self.starts.len == 0) {
            try writer.writeByte(' ');
            return;
        }
        try writer.writeByte('\n');
        try writer.writeAll(self.indent);
        self.cursor = self.starts[0];
    }

    fn writeCell(self: *RowLayout, writer: *std.Io.Writer, column: usize, text: []const u8) !void {
        if (column > 0) {
            const gap: u32 = if (column >= self.starts.len) 1 else @intCast(@max(1, @as(i64, self.starts[column]) - @as(i64, self.cursor)));
            try writer.splatByteAll(' ', gap);
            self.cursor += gap;
        }
        try writer.writeAll(text);
        self.cursor += format.displayWidth(text);
    }
};

const lineStart = table_plan.lineStart;

test "the syntax dump walks a table's columns and cells" {
    const allocator = std.testing.allocator;
    var repo = source_mod.MemStore.init(allocator);
    defer repo.deinit();
    const text = "> n = 3\n> t = |@key A :int B| 1 (n) 2 4\n";
    const file = try repo.createFile("t.ki", 0o100644);
    try file.insert(0, text);
    const source = try repo.openFileConst(file.id);
    var parsed = try parse.run(.{ .allocator = allocator, .module = file.id, .source = &source });
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try syntax.format(&parsed.tree, text, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "column \"B\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "group") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "name \"n\"") != null);
}

test "the token check admits values and refuses everything that reads as code" {
    const allocator = std.testing.allocator;
    const columns = [_][]const u8{ "A", "B" };
    try std.testing.expect(try cellsAreValues(allocator, &columns, &.{&.{ "x", "\"y z\"" }}));
    try std.testing.expect(try cellsAreValues(allocator, &columns, &.{&.{ "3", "2024-01-02" }}));
    try std.testing.expect(try cellsAreValues(allocator, &columns, &.{&.{ "_", "true" }}));
    try std.testing.expect(try cellsAreValues(allocator, &columns, &.{&.{ "ada@example.com", "12.5" }}));
    try std.testing.expect(try cellsAreValues(allocator, &columns, &.{ &.{ "a", "b" }, &.{ "c", "d" } }));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "(1 + 1)", "b" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "a", "b c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "a\nb", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "> x = 1", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "// note", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "a", "b", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "(bold x)", "c" }}));
    try std.testing.expect(!try cellsAreValues(allocator, &columns, &.{&.{ "\"a\" \"b\"", "c" }}));
    // A multi-word column, as a spreadsheet's header gives it, still takes one cell.
    const spaced = [_][]const u8{ "Part", "In stock" };
    try std.testing.expect(try cellsAreValues(allocator, &spaced, &.{&.{ "Chain", "0" }}));
    try std.testing.expect(try cellsAreValues(allocator, spaced[1..], &.{&.{"5"}}));
}
