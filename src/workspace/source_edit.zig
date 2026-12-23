//! Pure syntax-driven source edit planners for Kiki documents: literal table column lookup,
//! insert, delete, rename, table realignment, and inline control seat literal writebacks.
//!
//! Every planner operates on a `table_plan.ParsedPage` (reusing cached `Artifact` parses when
//! current) and returns `table_plan.Outcome` without needing `Workspace` or `Scheduler`.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const parse = @import("../compiler/parse.zig");
const format = @import("../compiler/format.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const syntax = @import("../ir/syntax.zig");
const type_table = @import("../runtime/type_table.zig");
const source_codec = @import("source_codec.zig");
const table_plan = @import("table_plan.zig");

pub const Edit = table_plan.Edit;
pub const Plan = table_plan.Plan;
pub const Outcome = table_plan.Outcome;
pub const ParsedPage = table_plan.ParsedPage;

/// A literal's column, addressed by the table node and its index in the header.
pub const ColumnAt = struct { table: syntax.NodeId, column: usize };

/// Target column for a column edit: either a source byte offset or a table atom + column index.
pub const ColumnTarget = union(enum) {
    at: u32,
    column: struct { table: source_mod.Atom, index: usize },
};

pub const ColumnSide = enum { left, right };

fn resolveColumn(tree: *const syntax.Tree, bytes: []const u8, target: ColumnTarget) ?ColumnAt {
    switch (target) {
        .at => |pos| return columnAt(tree, bytes, pos),
        .column => |column| {
            const node_id = tree.nodeByAtom(column.table, .table) orelse return null;
            if (column.index >= tree.node(node_id).table(tree).column_count) return null;
            return .{ .table = node_id, .column = column.index };
        },
    }
}

/// Column of the table literal covering `offset`: the header item or cell touching `offset`,
/// else the previous item on the line, else the first item on the line.
pub fn columnAt(tree: *const syntax.Tree, bytes: []const u8, offset: u32) ?ColumnAt {
    const off: u32 = @intCast(@min(@as(usize, offset), bytes.len));
    const line_start = table_plan.lineStart(bytes, off);
    const line_end = table_plan.lineEnd(bytes, off);
    var node_id: syntax.NodeId = 1;
    while (node_id < tree.nodes.items.len) : (node_id += 1) {
        if (tree.nodeTag(node_id) != .table) continue;
        if (table_plan.lineStart(bytes, tree.nodeStart(node_id)) > off or table_plan.lineEnd(bytes, tree.nodeEnd(node_id)) < off) continue;
        const literal = tree.node(node_id).table(tree);
        if (literal.column_count == 0) continue;
        var column: ?usize = null;
        var best_start: u32 = 0;
        var first_on_line: ?usize = null;
        for (literal.columns, 0..) |item, index| {
            const start = tree.nodeStart(item);
            if (start < line_start or start >= line_end) continue;
            if (first_on_line == null) first_on_line = index;
            if (start <= off) {
                column = index;
                best_start = start;
            }
        }
        var first: usize = 0;
        for (literal.row_counts) |len| {
            for (literal.cells[first .. first + len], 0..) |cell, index| {
                const start = tree.nodeStart(cell);
                if (start < line_start or start >= line_end) continue;
                if (first_on_line == null) first_on_line = index;
                if (start <= off and (column == null or start >= best_start)) {
                    column = index;
                    best_start = start;
                }
            }
            first += len;
        }
        const chosen = column orelse first_on_line orelse continue;
        if (chosen >= literal.column_count) continue;
        return .{ .table = node_id, .column = chosen };
    }
    return null;
}

/// One edit of a column change: replace `[start, end)` with `text`, and the one space that
/// separates an inserted item from its neighbour. `text` is borrowed: `_`, the caller's header
/// text, or empty for a removal.
pub const ColumnEdit = struct {
    start: u32,
    end: u32,
    text: []const u8,
    space: Space = .none,

    pub const Space = enum { none, before, after };

    /// The replacement as one string. Caller frees.
    pub fn spelled(self: ColumnEdit, allocator: std.mem.Allocator) ![]u8 {
        return switch (self.space) {
            .none => allocator.dupe(u8, self.text),
            .before => std.mem.concat(allocator, u8, &.{ " ", self.text }),
            .after => std.mem.concat(allocator, u8, &.{ self.text, " " }),
        };
    }
};

/// The edits that add a column at index `at` (0 to the column count): `header` as its header
/// item, when the caller has not written it already, and a `_` in every row that has the header's
/// cell count. A row set aside for a wrong count keeps its cells; adding one would not mend it.
/// The table is not realigned: its whitespace stays what the author wrote.
pub fn columnInsertEdits(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    literal: syntax.Node.Table,
    at: usize,
    header: ?[]const u8,
) ![]ColumnEdit {
    var edits: std.ArrayList(ColumnEdit) = .empty;
    errdefer edits.deinit(allocator);
    if (header) |text| try edits.append(allocator, insertBeside(tree, literal.columns, at, text));
    var first: usize = 0;
    for (literal.row_counts) |len| {
        defer first += len;
        if (len != literal.column_count) continue;
        try edits.append(allocator, insertBeside(tree, literal.cells[first .. first + len], at, "_"));
    }
    return edits.toOwnedSlice(allocator);
}

/// The edits that remove column `column`: its header item when `header`, and its cell in every
/// row that has the header's cell count, each with the whitespace that separated it.
pub fn columnDeleteEdits(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    literal: syntax.Node.Table,
    column: usize,
    header: bool,
) ![]ColumnEdit {
    var edits: std.ArrayList(ColumnEdit) = .empty;
    errdefer edits.deinit(allocator);
    if (header) try edits.append(allocator, removeFrom(tree, literal.columns, column));
    var first: usize = 0;
    for (literal.row_counts) |len| {
        defer first += len;
        if (len != literal.column_count) continue;
        try edits.append(allocator, removeFrom(tree, literal.cells[first .. first + len], column));
    }
    return edits.toOwnedSlice(allocator);
}

fn insertBeside(tree: *const syntax.Tree, items: []const syntax.NodeId, at: usize, text: []const u8) ColumnEdit {
    if (at < items.len) {
        const start = tree.nodeStart(items[at]);
        return .{ .start = start, .end = start, .text = text, .space = .after };
    }
    const end = tree.nodeEnd(items[items.len - 1]);
    return .{ .start = end, .end = end, .text = text, .space = .before };
}

fn removeFrom(tree: *const syntax.Tree, items: []const syntax.NodeId, index: usize) ColumnEdit {
    if (index + 1 < items.len) return .{ .start = tree.nodeStart(items[index]), .end = tree.nodeStart(items[index + 1]), .text = "" };
    if (index > 0) return .{ .start = tree.nodeEnd(items[index - 1]), .end = tree.nodeEnd(items[index]), .text = "" };
    return .{ .start = tree.nodeStart(items[index]), .end = tree.nodeEnd(items[index]), .text = "" };
}

pub fn hasColumn(page: *const ParsedPage, target: ColumnTarget) bool {
    return resolveColumn(page.tree(), page.bytes, target) != null;
}

/// Plans a new column `name` left or right of the target column, with a `_` in every row that
/// has the header's cell count.
pub fn planColumnInsert(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    target: ColumnTarget,
    side: ColumnSide,
    name: []const u8,
) !Outcome(Plan) {
    if (page.has_errors) return .{ .rejected = table_plan.syntax_errors_reason };
    const tree = page.tree();
    const at = resolveColumn(tree, page.bytes, target) orelse return .not_applicable;
    const literal = tree.node(at.table).table(tree);
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    for (literal.columns) |column| {
        if (std.mem.eql(u8, tree.symbols.name(tree.node(column).column().name), trimmed)) {
            return .{ .rejected = "the table already has a column with that name" };
        }
    }
    if (trimmed.len == 0) return .{ .rejected = invalid_column_name_reason };
    const index = if (side == .left) at.column else at.column + 1;
    const edits = try columnInsertEdits(allocator, tree, literal, index, trimmed);
    defer allocator.free(edits);
    const expect: HeaderAfter = .{ .count = literal.column_count + 1, .index = index, .name = trimmed, .plain = true };
    if (!try headerReads(allocator, tree, page.bytes, at.table, edits, expect)) {
        return .{ .rejected = invalid_column_name_reason };
    }
    return .{ .ok = try planOfColumnEdits(allocator, page.source.id, edits) };
}

/// A planned column delete and what the host's question names.
pub const ColumnDelete = struct {
    plan: Plan,
    /// The column's name. Owned.
    name: []u8,
    /// The name the table is bound to, empty when none: a delete from a grid of a view changes
    /// the table the view reads, which the question names. Owned.
    table: []u8,
    /// Cells holding something other than `_` that go with the column.
    values: usize,
    /// Whether the column is the table's key.
    key: bool,

    pub fn deinit(self: *ColumnDelete, allocator: std.mem.Allocator) void {
        self.plan.deinit(allocator);
        allocator.free(self.name);
        allocator.free(self.table);
        self.* = undefined;
    }
};

/// Plans removing the target column: its header item, decorations and all, and its cell in
/// every row that has the header's cell count.
pub fn planColumnDelete(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    target: ColumnTarget,
) !Outcome(ColumnDelete) {
    if (page.has_errors) return .{ .rejected = table_plan.syntax_errors_reason };
    const tree = page.tree();
    const at = resolveColumn(tree, page.bytes, target) orelse return .not_applicable;
    const literal = tree.node(at.table).table(tree);
    if (literal.column_count < 2) return .{ .rejected = "a table keeps at least one column" };

    var values: usize = 0;
    var first: usize = 0;
    for (literal.row_counts) |len| {
        defer first += len;
        if (len != literal.column_count) continue;
        const span = tree.nodeSpan(literal.cells[first + at.column]);
        if (!std.mem.eql(u8, page.bytes[span.start .. span.start + span.len], "_")) values += 1;
    }
    const column = tree.node(literal.columns[at.column]).column();
    const edits = try columnDeleteEdits(allocator, tree, literal, at.column, true);
    defer allocator.free(edits);
    var plan = try planOfColumnEdits(allocator, page.source.id, edits);
    errdefer plan.deinit(allocator);
    const name = try allocator.dupe(u8, tree.symbols.name(column.name));
    errdefer allocator.free(name);
    return .{ .ok = .{
        .plan = plan,
        .name = name,
        .table = try allocator.dupe(u8, table_plan.bindingName(tree, at.table)),
        .values = values,
        .key = column.role == .key,
    } };
}

/// The literal column a target names: its table's atom and its name.
pub const NamedColumn = struct {
    table: source_mod.Atom,
    /// Owned.
    name: []u8,
};

pub fn columnName(allocator: std.mem.Allocator, page: *const ParsedPage, target: ColumnTarget) !?NamedColumn {
    const tree = page.tree();
    const at = resolveColumn(tree, page.bytes, target) orelse return null;
    const literal = tree.node(at.table).table(tree);
    const name = tree.symbols.name(tree.node(literal.columns[at.column]).column().name);
    return .{ .table = tree.nodeAtom(at.table), .name = try allocator.dupe(u8, name) };
}

/// Plans renaming the target column to `name`: the name in its header item, leaving a type or
/// decoration as written, and every use, each given by the atom of its first byte.
pub fn planColumnRename(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    target: ColumnTarget,
    name: []const u8,
    uses: []const source_mod.Atom,
) !Outcome(Plan) {
    if (page.has_errors) return .{ .rejected = table_plan.syntax_errors_reason };
    const tree = page.tree();
    const at = resolveColumn(tree, page.bytes, target) orelse return .not_applicable;
    const literal = tree.node(at.table).table(tree);
    const item = literal.columns[at.column];
    const old = tree.symbols.name(tree.node(item).column().name);
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (std.mem.eql(u8, trimmed, old)) return .{ .rejected = "the column already has that name" };
    for (literal.columns) |column| {
        if (std.mem.eql(u8, tree.symbols.name(tree.node(column).column().name), trimmed)) {
            return .{ .rejected = "the table already has a column with that name" };
        }
    }
    if (trimmed.len == 0) return .{ .rejected = invalid_column_name_reason };

    var edits: std.ArrayList(ColumnEdit) = .empty;
    defer edits.deinit(allocator);
    const span = tree.nodeSpan(item);
    const header_tok = findIdentifierTokenIn(tree, span.start, span.start + span.len, old);
    const header_start = if (header_tok) |t| t.start else wordIn(page.bytes, span.start, span.start + span.len, old) orelse
        return .{ .rejected = invalid_column_name_reason };
    const header_end = if (header_tok) |t| t.start + t.len else header_start + @as(u32, @intCast(old.len));
    try edits.append(allocator, .{ .start = header_start, .end = header_end, .text = trimmed });
    for (uses) |atom| {
        const start = (try page.source.atomToPos(atom)) orelse
            return .{ .rejected = "the page changed since its uses were found" };
        if (findIdentifierTokenAt(tree, start, old)) |tok| {
            try edits.append(allocator, .{ .start = tok.start, .end = tok.start + tok.len, .text = trimmed });
        } else {
            if (wordIn(page.bytes, start, start + @as(u32, @intCast(old.len)), old) != start) {
                return .{ .rejected = "the page changed since its uses were found" };
            }
            try edits.append(allocator, .{ .start = start, .end = start + @as(u32, @intCast(old.len)), .text = trimmed });
        }
    }
    std.mem.sort(ColumnEdit, edits.items, {}, editBefore);
    var write: usize = 0;
    for (edits.items) |edit| {
        if (write > 0 and edits.items[write - 1].start == edit.start) continue;
        edits.items[write] = edit;
        write += 1;
    }
    edits.shrinkRetainingCapacity(write);

    const expect: HeaderAfter = .{ .count = literal.column_count, .index = at.column, .name = trimmed, .plain = false };
    if (!try headerReads(allocator, tree, page.bytes, at.table, edits.items, expect)) {
        return .{ .rejected = invalid_column_name_reason };
    }
    return .{ .ok = try planOfColumnEdits(allocator, page.source.id, edits.items) };
}

/// Plans a scalar seat write: replaces the one literal an expression control's atom addresses
/// (`toggle false`), through the same literal codec a table cell uses.
pub fn planSeatEdit(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    types: *const type_table.Table,
    atom: source_mod.Atom,
    ty: type_table.TypeId,
    value: source_codec.LiteralCellValue,
) !?Plan {
    if (page.has_errors) return null;
    const tree = page.tree();
    const node_id = table_plan.literalCellNodeByAtom(tree, atom, false) orelse return null;
    var replacement: std.Io.Writer.Allocating = .init(allocator);
    defer replacement.deinit();
    if (!try source_codec.formatLiteralCellValue(types, ty, value, .expression, .quoted, &replacement.writer)) return null;
    const span = tree.nodeSpan(node_id);
    const edits = try allocator.alloc(Edit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{
        .start = span.start,
        .end = span.start + span.len,
        .replacement = try allocator.dupe(u8, replacement.written()),
    };
    return .{ .file = page.source.id, .edits = edits };
}

/// Plans the realignment of the table literal at `pos`: whitespace-only edits that give every
/// column one width (its widest header item or cell plus two spaces) in the header and in
/// every row, and put each row's indent under the header's first column.
pub fn planRealign(
    allocator: std.mem.Allocator,
    page: *const ParsedPage,
    pos: u32,
) !Outcome(Plan) {
    if (page.has_errors) return .{ .rejected = table_plan.syntax_errors_reason };
    const tree = page.tree();
    const node_id = tableAt(tree, pos) orelse return .not_applicable;
    const literal = tree.node(node_id).table(tree);
    if (!literal.hasLineRows() or literal.column_count == 0) return .not_applicable;

    const widths = try allocator.alloc(u32, literal.column_count);
    defer allocator.free(widths);
    for (widths, literal.columns) |*width, column| width.* = spanDisplayWidth(tree, page.bytes, column);

    // Rows on the header line keep their single spaces; only rows on their own lines align.
    var first: usize = 0;
    for (literal.row_counts, 0..) |len, row_index| {
        defer first += len;
        if (row_index < literal.header_rows) continue;
        for (0..@min(len, literal.column_count)) |column| {
            widths[column] = @max(widths[column], spanDisplayWidth(tree, page.bytes, literal.cells[first + column]));
        }
    }
    const header_line = table_plan.lineStart(page.bytes, tree.nodeStart(literal.columns[0]));
    const first_column = format.displayWidth(page.bytes[header_line..tree.nodeStart(literal.columns[0])]);

    var edits: std.ArrayList(Edit) = .empty;
    errdefer {
        for (edits.items) |edit| allocator.free(edit.replacement);
        edits.deinit(allocator);
    }
    try alignLine(allocator, tree, page.bytes, literal.columns, widths, null, &edits);
    first = 0;
    for (literal.row_counts, 0..) |len, row_index| {
        defer first += len;
        if (row_index < literal.header_rows) continue;
        const cells = literal.cells[first .. first + @min(len, literal.column_count)];
        try alignLine(allocator, tree, page.bytes, cells, widths, first_column, &edits);
    }
    return .{ .ok = .{ .file = page.source.id, .edits = try edits.toOwnedSlice(allocator) } };
}

const invalid_column_name_reason = "a column name is one word, like Price or due_date";

/// What the table's header must read after a column edit: `count` columns, `name` at `index`,
/// and, when `plain`, with no type or decoration.
const HeaderAfter = struct { count: usize, index: usize, name: []const u8, plain: bool };

/// Whether applying `edits` leaves the page parsing and the table's header as `expect` says:
/// the check that a name the person typed is a column name.
fn headerReads(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    bytes: []const u8,
    table: syntax.NodeId,
    edits: []const ColumnEdit,
    expect: HeaderAfter,
) !bool {
    var post: std.ArrayList(u8) = .empty;
    defer post.deinit(allocator);
    var at: u32 = 0;
    for (edits) |edit| {
        try post.appendSlice(allocator, bytes[at..edit.start]);
        if (edit.space == .before) try post.append(allocator, ' ');
        try post.appendSlice(allocator, edit.text);
        if (edit.space == .after) try post.append(allocator, ' ');
        at = edit.end;
    }
    try post.appendSlice(allocator, bytes[at..]);
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(allocator);
    var post_tree = parse.parseRaw(allocator, post.items, &diagnostics) catch return false;
    defer post_tree.deinit();
    if (diagnostics.items.len != 0) return false;
    const start = tree.nodeStart(table);
    var node_id: syntax.NodeId = 1;
    while (node_id < post_tree.nodes.items.len) : (node_id += 1) {
        if (post_tree.nodeTag(node_id) != .table or post_tree.nodeStart(node_id) != start) continue;
        const after = post_tree.node(node_id).table(&post_tree);
        if (after.column_count != expect.count) return false;
        const column = post_tree.node(after.columns[expect.index]).column();
        if (expect.plain and (column.annotation != syntax.missing_node or column.presentation != syntax.missing_node)) return false;
        return std.mem.eql(u8, post_tree.symbols.name(column.name), expect.name);
    }
    return false;
}

fn findIdentifierTokenIn(tree: *const syntax.Tree, start: u32, end: u32, name: []const u8) ?syntax.Token {
    for (tree.tokens.items) |tok| {
        if (tok.start < start) continue;
        if (tok.start >= end) break;
        if (tok.tag != .identifier and tok.tag != .quoted_identifier) continue;
        if (std.mem.eql(u8, tree.symbols.name(tok.symbol), name)) return tok;
    }
    return null;
}

fn findIdentifierTokenAt(tree: *const syntax.Tree, start: u32, name: []const u8) ?syntax.Token {
    for (tree.tokens.items) |tok| {
        if (tok.start < start) continue;
        if (tok.start > start) break;
        if (tok.tag != .identifier and tok.tag != .quoted_identifier) continue;
        if (std.mem.eql(u8, tree.symbols.name(tok.symbol), name)) return tok;
    }
    return null;
}

/// The start of the first occurrence of the identifier `word` in `bytes[start..end]`, standing
/// alone: not part of a longer name. A name may hold a `-` between its letters (`due-date`), so
/// a `-` joins only when a letter is on both sides of it (`sort -Age` reads Age).
fn wordIn(bytes: []const u8, start: u32, end: u32, word: []const u8) ?u32 {
    const limit = @min(end, bytes.len);
    if (start > limit) return null;
    var from: usize = start;
    while (std.mem.indexOfPos(u8, bytes[0..limit], from, word)) |found| {
        const after = found + word.len;
        const joined_before = found > 0 and (isWordByte(bytes[found - 1]) or
            (bytes[found - 1] == '-' and found > 1 and isWordByte(bytes[found - 2])));
        const joined_after = after < bytes.len and (isWordByte(bytes[after]) or
            (bytes[after] == '-' and after + 1 < bytes.len and isWordByte(bytes[after + 1])));
        if (!joined_before and !joined_after) return @intCast(found);
        from = found + 1;
    }
    return null;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn editBefore(_: void, a: ColumnEdit, b: ColumnEdit) bool {
    return a.start < b.start;
}

fn planOfColumnEdits(allocator: std.mem.Allocator, module: source_mod.FileId, edits: []const ColumnEdit) !Plan {
    const out = try allocator.alloc(Edit, edits.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |edit| allocator.free(edit.replacement);
        allocator.free(out);
    }
    for (edits, out) |edit, *planned| {
        planned.* = .{ .start = edit.start, .end = edit.end, .replacement = try edit.spelled(allocator) };
        built += 1;
    }
    return .{ .file = module, .edits = out };
}

/// The innermost table literal whose span holds `pos`.
fn tableAt(tree: *const parse.Tree, pos: u32) ?syntax.NodeId {
    var best: ?syntax.NodeId = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (tree.nodes.items, 0..) |node, index| {
        if (node.tag != .table) continue;
        const id: syntax.NodeId = @intCast(index);
        const span = tree.nodeSpan(id);
        if (pos < span.start or pos > span.start + span.len or span.len >= best_len) continue;
        best = id;
        best_len = span.len;
    }
    return best;
}

fn spanDisplayWidth(tree: *const parse.Tree, bytes: []const u8, node_id: syntax.NodeId) u32 {
    const span = tree.nodeSpan(node_id);
    const end = @min(@as(usize, span.start) + span.len, bytes.len);
    if (span.start >= end) return 0;
    return format.displayWidth(bytes[span.start..end]);
}

/// Whitespace edits that put `items` (a header's columns or a row's cells, all on one line) at
/// the column widths, two spaces apart. `indent` sets the line's leading whitespace when given.
fn alignLine(
    allocator: std.mem.Allocator,
    tree: *const parse.Tree,
    bytes: []const u8,
    items: []const syntax.NodeId,
    widths: []const u32,
    indent: ?u32,
    edits: *std.ArrayList(Edit),
) !void {
    if (items.len == 0) return;
    if (indent) |want| {
        const first = tree.nodeStart(items[0]);
        const line = table_plan.lineStart(bytes, first);
        if (first - line != want) try appendSpaces(allocator, edits, line, first, want);
    }
    for (items[0 .. items.len - 1], 0..) |item, column| {
        const span = tree.nodeSpan(item);
        const item_end = span.start + span.len;
        const next_start = tree.nodeStart(items[column + 1]);
        const want = widths[column] - spanDisplayWidth(tree, bytes, item) + 2;
        if (next_start - item_end != want) try appendSpaces(allocator, edits, item_end, next_start, want);
    }
}

fn appendSpaces(allocator: std.mem.Allocator, edits: *std.ArrayList(Edit), start: u32, end: u32, count: u32) !void {
    const spaces = try allocator.alloc(u8, count);
    @memset(spaces, ' ');
    try edits.append(allocator, .{ .start = start, .end = end, .replacement = spaces });
}
