//! Table literals: the header and its column rules, each cell fitted to its column, nested tables,
//! keys, and the shaping of a list of rows into one table. These are methods of the checker's
//! `Builder`.

const std = @import("std");
const check_match = @import("check_match.zig");
const check_projection = @import("check_projection.zig");
const check_type = @import("check_type.zig");
const check = @import("check.zig");

const Builder = check.Builder;
const diagnostic = @import("diagnostic.zig");
const type_table = @import("../runtime/type_table.zig");
const value_format = @import("../runtime/value_format.zig");
const symbol_table = @import("../base/symbol_table.zig");
const nodeDecoratedControl = check.nodeDecoratedControl;
const Atom = check.Atom;
const numericJoin = check.numericJoin;
const Error = check.Error;
const infer = @import("infer.zig");
const typed = @import("../ir/typed.zig");
const core = @import("../ir/core.zig");

pub fn checkTable(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    return checkTableWithHints(self, node_id, null);
}

/// Checks a decorated literal table (`<present-table>` operand) after probing each header
/// column's decorator expression for a concrete identity input type (e.g. `date` from
/// `format.date`, `email` from `owner`, `decimal` from `format.money`).
pub fn checkDecoratedTable(self: *Builder, table_id: core.NodeId, spec_id: core.NodeId) Error!typed.NodeId {
    const spec_node = self.core_tree.node(spec_id);
    if (spec_node.tag != .record) return checkTableWithHints(self, table_id, null);
    const rec = spec_node.record(self.core_tree);
    const hints = try self.allocator.alloc(?typed.TypeId, rec.count());
    defer self.allocator.free(hints);
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        hints[i] = try probeHeaderColumnHint(self, field.value, field.symbol, 0);
    }
    return checkTableWithHints(self, table_id, hints);
}

/// Walks a header decorator chain `d_k(... d_1(col_sym, ...) ...)` to find the innermost concrete
/// identity input type (`T ... -> T`) constrained by the decorators, without mutating the typed
/// tree or emitting diagnostics.
fn probeHeaderColumnHint(
    self: *Builder,
    expr: core.NodeId,
    col_sym: symbol_table.SymbolId,
    depth: u8,
) Error!?typed.TypeId {
    if (expr == core.missing_node or depth >= 16) return null;
    const node = self.core_tree.node(expr);
    if (node.tag != .apply) return null;
    const parts = node.apply(self.core_tree);
    if (parts.args.len == 0) return null;
    const arg = parts.args[0];
    const arg_node = self.core_tree.node(arg);
    const is_seed = arg_node.tag == .name_ref and arg_node.nameRef() == col_sym;
    if (!is_seed) {
        if (try probeHeaderColumnHint(self, arg, col_sym, depth + 1)) |inner| return inner;
    }
    if (try probeCalleeIdentityInput(self, parts.callee, parts.args.len, depth + 1)) |hint| return hint;
    // Polymorphic `choice : fn [a] -> (face a)` carries its column type in its options list.
    if (parts.args.len == 2) {
        if (try probeChoiceListHint(self, parts.callee, parts.args[1], depth + 1)) |hint| return hint;
    }
    return null;
}

fn probeChoiceListHint(self: *Builder, callee: core.NodeId, list_arg: core.NodeId, depth: u8) Error!?typed.TypeId {
    if (depth >= 16) return null;
    const ty = (try peekDecoratorType(self, callee, depth + 1)) orelse return null;
    const func = switch (self.types.get(ty)) {
        .func => |f| f,
        else => return null,
    };
    const is_choice_fn = blk: {
        if (func.params.len == 1) {
            const list_param_elem = switch (self.types.get(func.params[0])) {
                .list => |e| e,
                else => break :blk false,
            };
            const face_elem = switch (self.types.get(func.ret)) {
                .face => |e| e,
                else => break :blk false,
            };
            break :blk list_param_elem == face_elem;
        }
        break :blk false;
    };
    if (!is_choice_fn) return null;
    if (try peekDecoratorType(self, list_arg, depth + 1)) |list_ty| {
        const unfolded = self.types.unfolded(list_ty);
        if (self.types.get(unfolded) == .list) {
            const elem = self.types.get(unfolded).list;
            if (self.types.get(elem) == .prim) return elem;
        }
    }
    const list_node = self.core_tree.node(list_arg);
    if (list_node.tag != .list) return null;
    const items = self.core_tree.extra.slice(list_node.range());
    if (items.len == 0) return null;
    var hint: ?typed.TypeId = null;
    for (items) |item_id| {
        const item_ty = coreLiteralPrimHint(self.core_tree, item_id) orelse return null;
        if (hint) |prev| {
            if (prev == item_ty) continue;
            if (numericJoin(prev, item_ty)) |wider| {
                hint = wider;
            } else {
                return null;
            }
        } else {
            hint = item_ty;
        }
    }
    return hint;
}

fn coreLiteralPrimHint(tree: *const core.Tree, node_id: core.NodeId) ?typed.TypeId {
    const node = tree.node(node_id);
    return switch (node.tag) {
        .unary => if (node.unary().op == .neg) coreLiteralPrimHint(tree, node.unary().operand) else null,
        .int_lit => .int,
        .decimal_lit => .decimal,
        .float_lit => .float,
        .bool_lit => .bool,
        .date_lit => .date,
        .time_lit => .time,
        .timestamp_lit => .timestamp,
        .duration_lit => .duration,
        .string_lit => .string,
        .email_lit => .email,
        .url_lit => .url,
        else => null,
    };
}

fn probeCalleeIdentityInput(self: *Builder, callee: core.NodeId, arity: usize, depth: u8) Error!?typed.TypeId {
    if (callee == core.missing_node or depth >= 16) return null;
    const node = self.core_tree.node(callee);
    // Inline lambdas, sections (`$ |> format.money "USD"`), and desugared function composition.
    if (node.tag == .@"fn") {
        const f = node.func(self.core_tree);
        if (f.count != arity or f.count == 0) return null;
        const param_node = self.core_tree.node(f.params[0]);
        if (param_node.tag != .bind_pattern) return null;
        return probeHeaderColumnHint(self, f.body, param_node.bindPattern().symbol, depth + 1);
    }
    const ty = (try peekDecoratorType(self, callee, depth + 1)) orelse return null;
    return switch (self.types.get(ty)) {
        .face => |elem| if (arity == 1 and self.types.get(elem) == .prim) elem else null,
        .func => |f| blk: {
            if (f.params.len + 1 == arity) {
                if (self.types.get(f.ret) == .face) {
                    const elem = self.types.get(f.ret).face;
                    if (self.types.get(elem) == .prim) break :blk elem;
                }
            }
            if (f.params.len != arity or f.params.len == 0) break :blk null;
            const param = f.params[0];
            if (param != f.ret) break :blk null;
            break :blk switch (self.types.get(param)) {
                .prim => param,
                else => null,
            };
        },
        else => null,
    };
}

fn peekDecoratorType(self: *Builder, expr: core.NodeId, depth: u8) Error!?typed.TypeId {
    if (expr == core.missing_node or depth >= 16) return null;
    const node = self.core_tree.node(expr);
    switch (node.tag) {
        .name_ref => {
            const symbol = node.nameRef();
            if (self.localRef(symbol)) |local_ref| {
                return try self.engine.resolveFresh(local_ref, .generalize);
            }
            if (self.resolver.bindings.get(symbol)) |binding| {
                switch (binding) {
                    .local_def => {
                        if (self.resolver.group_index.contains(symbol)) return null;
                        const def = try self.resolveBinding(symbol, self.core_tree.nodeOrigin(expr));
                        if (self.resolver.group_index.contains(symbol)) return null;
                        return def.ty;
                    },
                    .module_ref => return null,
                }
            }
            if (self.env.findUnqualifiedMember(self.symbols, symbol)) |found| return found.entry.ty;
            return null;
        },
        .field_access => {
            const access = node.fieldAccess();
            const receiver = self.core_tree.node(access.receiver);
            if (receiver.tag != .name_ref or self.localRef(receiver.nameRef()) != null) return null;
            return switch (self.env.findQualifiedMember(self.symbols, &self.resolver.bindings, receiver.nameRef(), access.member, false)) {
                .found_import => |found| found.entry.ty,
                .found_std => |found| found.entry.ty,
                else => null,
            };
        },
        .apply => {
            const parts = node.apply(self.core_tree);
            const callee_ty = (try peekDecoratorType(self, parts.callee, depth + 1)) orelse return null;
            return switch (self.types.get(callee_ty)) {
                .func => |f| if (f.params.len == parts.args.len) f.ret else null,
                else => null,
            };
        },
        else => return null,
    }
}

fn checkTableWithHints(self: *Builder, node_id: core.NodeId, decorator_hints: ?[]const ?typed.TypeId) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    if (node.rowTail() != core.missing_node) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return self.errorNode(origin);
    }
    const parts = node.table(self.core_tree);
    const column_count = parts.columnCount();
    if (column_count == 0) {
        try self.addDiagnostic(.expected_identifier, origin);
        return self.errorNode(origin);
    }
    // Rows that do not fit the header are set aside with a warning so the rest of the table
    // still compiles. `rows` records each valid row's first cell index and source row index.
    var rows: std.ArrayList(SourceRow) = .empty;
    defer rows.deinit(self.allocator);
    var cell_index: usize = 0;
    for (parts.row_counts, 0..) |row_count, source_row| {
        defer cell_index += row_count;
        if (row_count == column_count) {
            try rows.append(self.allocator, .{ .first = cell_index, .source_row = source_row });
            continue;
        }
        try self.addWarning(.table_row_arity_mismatch, self.core_tree.nodeOrigin(parts.cells[cell_index]), .{ .count_pair = .{
            .expected = @intCast(column_count),
            .got = row_count,
        } });
    }

    var blocked = false;
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var annotated: std.ArrayList(bool) = .empty;
    defer annotated.deinit(self.allocator);
    var key_lineage: u8 = 0;
    var owner_lineage: u8 = 0;
    for (0..column_count) |index| {
        const col = parts.column(index);
        const symbol = col.symbol;
        const type_node = col.ty;
        const has_annotation = type_node != core.missing_node;
        const ref = if (has_annotation)
            try check_type.annotationRef(self, type_node)
        else
            try self.engine.fresh(.none);
        if (col.role == .key and key_lineage == 0) {
            key_lineage = @intCast(index + 1);
        } else if (col.role == .owner) {
            if (owner_lineage != 0) {
                try self.addWarning(.table_two_owner_columns, origin, .none);
            } else {
                owner_lineage = @intCast(index + 1);
            }
            if (has_annotation) {
                const target_inner = self.engine.optionalInner(ref) orelse ref;
                const email_ref = try self.engine.concrete(.email);
                if (!try self.tryUnify(email_ref, target_inner)) {
                    try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                        .lhs = .email,
                        .rhs = try self.engine.resolveFresh(target_inner, .generalize),
                    } }, null);
                    blocked = true;
                }
            }
        }
        const name_id = try self.types.internName(self.symbols.name(symbol));
        for (fields.items) |existing| {
            if (existing.name == name_id) {
                try self.addDiagnosticFull(.duplicate_field, origin, .{ .symbol = symbol }, null);
                blocked = true;
            }
        }
        try fields.append(self.allocator, .{ .name = name_id, .ref = ref });
        try annotated.append(self.allocator, has_annotation);
    }

    // Every kept row's cell expressions are checked first. An error inside a cell's own
    // expression is an authoring error like any other and fails the table; only the fit of
    // a well-formed cell to its column is judged row by row below.
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    for (rows.items) |source| {
        for (parts.cells[source.first .. source.first + column_count], 0..) |cell, column| {
            const checked = try checkCell(self, cell, fields.items[column].ref, origin);
            if (self.isErrorNode(checked)) blocked = true;
            try children.append(self.allocator, checked);
        }
    }
    if (blocked) return self.errorNode(origin);

    // Column target resolution order: explicit `:T`, concrete header decorator hint (if empty
    // or at least one row fits), then majority consensus across rows matching pinned columns.
    const targets = try self.allocator.alloc(ColumnTarget, column_count);
    defer self.allocator.free(targets);
    const hint_active = try self.allocator.alloc(bool, column_count);
    defer self.allocator.free(hint_active);
    @memset(hint_active, false);

    var column_cells: std.ArrayList(typed.NodeId) = .empty;
    defer column_cells.deinit(self.allocator);
    for (0..column_count) |column| {
        column_cells.clearRetainingCapacity();
        var index = column;
        while (index < children.items.len) : (index += column_count) {
            try column_cells.append(self.allocator, children.items[index]);
        }
        if (annotated.items[column]) {
            const target = fields.items[column].ref;
            targets[column] = .{ .ref = target, .inner = self.engine.optionalInner(target) };
            continue;
        }
        const role = parts.column(column).role;
        const decorator_hint: ?typed.TypeId = if (decorator_hints) |hints|
            (if (column < hints.len) hints[column] else null)
        else
            null;
        const hint: ?typed.TypeId = if (role == .owner) .email else decorator_hint;
        if (hint) |hint_ty| {
            if (hintMatchesCells(self, hint_ty, column_cells.items)) {
                hint_active[column] = true;
                const base = try self.engine.concrete(hint_ty);
                const target = if (try anyOptional(self, column_cells.items))
                    try self.engine.optionalOf(base)
                else
                    base;
                targets[column] = .{ .ref = target, .inner = self.engine.optionalInner(target) };
                fields.items[column].ref = target;
            } else if (role == .owner) {
                const actual_ty = if (column_cells.items.len > 0)
                    try self.engine.resolveFresh(self.refOf(column_cells.items[0]), .generalize)
                else
                    .none;
                try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                    .lhs = .email,
                    .rhs = actual_ty,
                } }, null);
                blocked = true;
            }
        }
    }
    if (blocked) return self.errorNode(origin);

    // Determine which rows satisfy every pinned (annotated or active-hinted) column so rows
    // rejected by explicit headers cannot pollute consensus inference of unannotated columns.
    const row_count_total = rows.items.len;
    const row_passes_pinned = try self.allocator.alloc(bool, row_count_total);
    defer self.allocator.free(row_passes_pinned);
    @memset(row_passes_pinned, true);
    var has_pinned = false;
    for (0..column_count) |column| {
        if (annotated.items[column] or hint_active[column]) {
            has_pinned = true;
            break;
        }
    }
    if (has_pinned) {
        for (0..row_count_total) |row_idx| {
            const cells = children.items[row_idx * column_count ..][0..column_count];
            for (cells, targets, 0..) |cell, target, column| {
                if (!annotated.items[column] and !hint_active[column]) continue;
                const core_cell = parts.cells[rows.items[row_idx].first + column];
                if (!try cellFitsPinned(self, target, cell, annotated.items[column], core_cell)) {
                    row_passes_pinned[row_idx] = false;
                    break;
                }
            }
        }
    }

    // Infer targets for unannotated, unhinted columns by majority consensus across rows that
    // passed the pinned columns.
    for (0..column_count) |column| {
        if (annotated.items[column] or hint_active[column]) continue;
        column_cells.clearRetainingCapacity();
        for (0..row_count_total) |row_idx| {
            if (!row_passes_pinned[row_idx]) continue;
            try column_cells.append(self.allocator, children.items[row_idx * column_count + column]);
        }
        const target = if (try viewAbsorbable(self, column_cells.items) and !try sameTypedTables(self, column_cells.items))
            try self.engine.concrete(.view)
        else blk: {
            const any_opt = try anyOptional(self, column_cells.items);
            const base = switch (try consensusColumnType(self, column_cells.items)) {
                .concrete => |winner| try self.engine.concrete(winner),
                .numeric_var => try self.engine.fresh(.numeric),
                .none => if (any_opt) try self.engine.fresh(.none) else fields.items[column].ref,
            };
            break :blk if (any_opt) try self.engine.optionalOf(base) else base;
        };
        const inner = self.engine.optionalInner(target);
        targets[column] = .{ .ref = target, .inner = inner };
        fields.items[column].ref = target;
    }

    // Fit every kept row to the targets. Pinned columns are checked first so a row rejected
    // by an explicit header cannot leak its types into an unannotated column.
    // Store surviving row anchors on the typed node so lowering can key them.
    var kept: std.ArrayList(typed.NodeId) = .empty;
    defer kept.deinit(self.allocator);
    var anchors: std.ArrayList(u32) = .empty;
    defer anchors.deinit(self.allocator);
    const row_fitted = try self.allocator.alloc(typed.NodeId, column_count);
    defer self.allocator.free(row_fitted);
    var row: usize = 0;
    while (row * column_count < children.items.len) : (row += 1) {
        const cells = children.items[row * column_count ..][0..column_count];
        var row_ok = true;
        inline for (.{ true, false }) |want_pinned| {
            if (!row_ok or blocked) break;
            for (cells, targets, 0..) |cell, target, column| {
                const is_pinned = annotated.items[column] or hint_active[column];
                if (is_pinned != want_pinned) continue;
                const actual = self.refOf(cell);
                if (self.isBlocked(actual)) {
                    blocked = true;
                    row_ok = false;
                    break;
                }
                if (try fitCell(self, target, cell)) |fitted| {
                    row_fitted[column] = fitted;
                    continue;
                }
                if (!hint_active[column]) {
                    if (try widenCellToText(self, target, parts.cells[rows.items[row].first + column])) |text| {
                        row_fitted[column] = text;
                        continue;
                    }
                }
                try self.addWarning(.table_row_type_mismatch, self.typed_tree.nodeOrigin(cell), .{ .type_pair = .{
                    .lhs = try self.engine.resolveFresh(target.ref, .generalize),
                    .rhs = try self.engine.resolveFresh(actual, .generalize),
                } });
                row_ok = false;
                break;
            }
        }
        if (row_ok) {
            try kept.appendSlice(self.allocator, row_fitted);
            const anchor = parts.rowAnchor(rows.items[row].source_row);
            try anchors.append(self.allocator, @truncate(anchor));
            try anchors.append(self.allocator, @intCast(anchor >> 32));
        }
    }
    if (blocked) return self.errorNode(origin);
    if (kept.items.len == 0) {
        for (0..column_count) |column| {
            if (!annotated.items[column] and !hint_active[column]) {
                const fresh = try self.engine.fresh(.none);
                fields.items[column].ref = fresh;
                try self.zonk_table.pending_text_columns.append(self.allocator, fresh);
            }
        }
    }

    const layout = try tableLayoutExtra(self, fields.items, anchors.items, key_lineage, owner_lineage);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, kept.items);
    const range = try handle.commit(self.allocator);
    const row_type = try self.engine.recordOf(fields.items);
    const table_node = try self.addTyped(.{ .tag = .table, .a = range.start, .b = range.len, .c = layout }, origin, try self.engine.tableOf(row_type));
    for (0..column_count) |index| {
        if (parts.column(index).role == .key) {
            try flagDuplicateKeys(self, kept.items, column_count, index);
            try self.zonk_table.pending_key_insert_facts.append(self.allocator, .{ .table = table_node, .column = index });
        }
    }
    return table_node;
}

pub const SourceRow = struct { first: usize, source_row: usize };

/// Checks literal cells against written `choice` lists on a decorated literal table.
/// Violations warn on the offending cell without discarding its row.
pub fn checkColumnRules(self: *Builder, table: typed.NodeId, projection: typed.NodeId) Error!void {
    if (self.typed_tree.node(table).tag != .table) return;
    const record = projectionRecord(self, projection);
    const columns = self.typed_tree.extra.slice(self.typed_tree.node(record).range());
    const cells = self.typed_tree.extra.slice(self.typed_tree.node(table).range());
    if (columns.len == 0 or cells.len % columns.len != 0) return;
    for (columns, 0..) |column, index| {
        try flagCellsOutsideChoice(self, cells, columns.len, index, column);
    }
}

fn flagCellsOutsideChoice(self: *Builder, cells: []const typed.NodeId, column_count: usize, column: usize, value: typed.NodeId) Error!void {
    const control = nodeDecoratedControl(&self.typed_tree, self.symbols, value) orelse return;
    const options = control.options(self.symbols);
    if (control.spec.control != .choice or options.len == 0) return;
    const col_ty = try self.engine.resolveFresh(self.refOf(value), .default);
    var text_buf: std.Io.Writer.Allocating = .init(self.allocator);
    defer text_buf.deinit();
    var row: usize = 0;
    while (row * column_count < cells.len) : (row += 1) {
        const cell = cells[row * column_count + column];
        text_buf.clearRetainingCapacity();
        if (!try check_projection.formatConstantChoiceOption(self, cell, &text_buf.writer)) continue;
        if (!value_format.choiceOptionsContain(self.types, col_ty, options, text_buf.written())) {
            try self.addWarning(.table_cell_outside_choice, self.typed_tree.nodeOrigin(cell), .none);
        }
    }
}

/// A string key column is defaulted on insert so callers may omit it and let the planner
/// synthesize a fresh key. Recorded per literal `.table` node (never on the global `TypeTable`)
/// so structurally identical unkeyed tables cannot inherit key defaults.
pub fn registerKeyInsertFacts(self: *Builder, table: typed.NodeId, column: usize) Error!void {
    const table_ty = try self.engine.resolveFresh(self.refOf(table), .default);
    const row_ty = self.types.tableRow(table_ty) orelse return;
    const row = switch (self.types.get(row_ty)) {
        .record => |rec| rec,
        else => return,
    };
    if (column >= row.fields.len or row.fields[column].ty != .string) return;
    const fields = try self.allocator.dupe(type_table.Field, row.fields);
    defer self.allocator.free(fields);
    fields[column].ty = try self.types.intern(.{ .optional = .string });
    const insert_row = try self.types.intern(.{ .record = .{ .fields = fields } });
    try self.zonk_table.key_insert_facts.put(self.allocator, table, .{ .insert_row = insert_row, .update_row = row_ty, .can_delete = true });
}

/// Resolves write facts for a mutation target: checks value-scoped literal key facts along
/// the target's def/query chain before falling back to provider-scoped facts on `TypeTable`.
pub fn tableFactsForTarget(self: *const Builder, target: typed.NodeId, row_ty: type_table.TypeId) ?type_table.TableFacts {
    var current = target;
    var depth: usize = 0;
    while (current != typed.missing_node and depth < 16) : (depth += 1) {
        if (self.zonk_table.key_insert_facts.get(current)) |facts| {
            if (facts.update_row == row_ty) return facts;
            break;
        }
        const node = self.typed_tree.node(current);
        switch (node.tag) {
            .name_ref => current = node.a,
            .scope => {
                const items = self.typed_tree.extra.slice(node.range());
                current = if (items.len > 0) items[items.len - 1] else break;
            },
            .query => {
                const items = self.typed_tree.extra.slice(node.range());
                current = if (items.len > 0) items[0] else break;
            },
            .column_presentation, .brand_cast => current = node.a,
            else => break,
        }
    }
    return self.types.tableFacts(row_ty);
}

/// The projection record itself, behind the scope that binds decorated operands.
pub fn projectionRecord(self: *const Builder, node_id: typed.NodeId) typed.NodeId {
    const node = self.typed_tree.node(node_id);
    if (node.tag != .scope) return node_id;
    const items = self.typed_tree.extra.slice(node.range());
    return items[items.len - 1];
}

fn flagDuplicateKeys(self: *Builder, cells: []const typed.NodeId, column_count: usize, column: usize) Error!void {
    var first_row = std.AutoHashMap(u64, usize).init(self.allocator);
    defer first_row.deinit();
    var flagged = std.AutoHashMap(usize, void).init(self.allocator);
    defer flagged.deinit();
    var row: usize = 0;
    while (row * column_count < cells.len) : (row += 1) {
        const cell = cells[row * column_count + column];
        const value = literalKeyValue(self, cell) orelse continue;
        const slot = try first_row.getOrPut(value);
        if (!slot.found_existing) {
            slot.value_ptr.* = row;
            continue;
        }
        const earlier = slot.value_ptr.*;
        if (!flagged.contains(earlier)) {
            try flagged.put(earlier, {});
            try self.addWarning(.table_duplicate_key, self.typed_tree.nodeOrigin(cells[earlier * column_count + column]), .none);
        }
        try self.addWarning(.table_duplicate_key, self.typed_tree.nodeOrigin(cell), .none);
    }
}

/// A key cell's comparable value when it is written out: a literal's bits (a string's bits
/// are its interned symbol, so equal text compares equal). Null for a computed cell or a
/// null, which the column's type already rejects.
fn literalKeyValue(self: *Builder, cell: typed.NodeId) ?u64 {
    const node = self.typed_tree.node(cell);
    if (node.tag == .wrap_cast) {
        const inner = self.typed_tree.node(node.unary());
        if (inner.tag != .literal) return null;
        return inner.literalValue();
    }
    if (node.tag != .literal) return null;
    // A bare literal in an optional column is `null` (bits 0); non-null values arrive in
    // `.wrap_cast` above, so skip bare nulls to keep them distinct from literal 0.
    const ref = self.refOf(cell);
    if (self.engine.optionalInner(ref) != null) return null;
    if (self.engine.peekConcrete(ref)) |id| {
        if (self.types.typeIsNullable(id)) return null;
    }
    return node.literalValue();
}

pub const ColumnTarget = struct {
    ref: infer.Ref,
    /// The element type when the column is optional; cells then unify with it and wrap.
    inner: ?infer.Ref,
};

/// Side-effect-free probe of whether `cell` fits a pinned (annotated or decorator-hinted)
/// column target, used to exclude rows failing pinned headers before consensus-typing
/// unannotated columns. Never allocates typed nodes under a rolled-back engine snapshot.
fn cellFitsPinned(
    self: *Builder,
    target: ColumnTarget,
    cell: typed.NodeId,
    is_annotated: bool,
    core_cell: core.NodeId,
) Error!bool {
    const actual = self.refOf(cell);
    if (self.isBlocked(actual)) return false;
    const expected_inner = target.inner orelse target.ref;
    const actual_inner = if (target.inner != null) blk: {
        if (self.engine.optionalInner(actual)) |inner| {
            if (self.engine.isUnconstrained(inner)) return true; // bare null (`_`)
            break :blk inner;
        }
        break :blk actual;
    } else blk: {
        if (self.engine.optionalInner(actual) != null) return false;
        break :blk actual;
    };

    const snap = self.engine.snapshot();
    defer self.engine.rollback(snap);
    if (try self.tryUnify(expected_inner, actual_inner)) return true;

    const exp_concrete = self.engine.peekConcrete(expected_inner);
    const act_concrete = self.engine.peekConcrete(actual_inner);
    if (act_concrete == .int and (exp_concrete == .decimal or exp_concrete == .float)) return true;
    if (is_annotated and exp_concrete == .string and self.core_tree.node(core_cell).cellText() != null) return true;
    if (exp_concrete == .view) {
        if (act_concrete) |id| switch (id) {
            .string, .email, .url, .chart => return true,
            else => {},
        };
        if (self.engine.tableRow(actual_inner) != null) return true;
        if (self.engine.listElem(actual_inner)) |elem| {
            if (self.engine.tableRow(elem) != null) return true;
            if (self.engine.peekConcrete(elem)) |elem_id| switch (elem_id) {
                .view, .string, .email, .url => return true,
                else => {},
            };
        }
    }
    return false;
}

/// True when `hint` applies: column has no non-null cells, or at least one fits `hint`.
/// All-mismatched columns return false so row inference runs and `<present-table>` reports the error.
fn hintMatchesCells(self: *Builder, hint: typed.TypeId, cells: []const typed.NodeId) bool {
    var non_null: usize = 0;
    var matched: usize = 0;
    for (cells) |cell| {
        const ref = self.refOf(cell);
        const inner_ref = if (self.engine.optionalInner(ref)) |inner| blk: {
            if (self.engine.isUnconstrained(inner)) continue; // bare null (`_`)
            break :blk inner;
        } else ref;
        non_null += 1;
        if (self.engine.peekConcrete(inner_ref)) |id| {
            if (id == hint or (id == .int and (hint == .decimal or hint == .float))) {
                matched += 1;
            }
        } else if (self.engine.peekUnbound(inner_ref)) |info| {
            if (info.constraint.num and (hint == .int or hint == .decimal or hint == .float)) {
                matched += 1;
            }
        }
    }
    return non_null == 0 or matched > 0;
}

pub const Consensus = union(enum) {
    concrete: typed.TypeId,
    numeric_var,
    none,
};

/// Majority-consensus type for an unannotated column (merging ints into `decimal`/`float`,
/// ties broken by earliest row). Returns `.none` when empty or compound values win.
fn consensusColumnType(self: *Builder, cells: []const typed.NodeId) Error!Consensus {
    const Vote = struct { result: Consensus, count: usize, first: usize };
    var votes: std.ArrayList(Vote) = .empty;
    defer votes.deinit(self.allocator);

    var int_concrete_count: usize = 0;
    var num_lit_count: usize = 0;
    var int_first: usize = std.math.maxInt(usize);
    var dec_count: usize = 0;
    var dec_first: usize = std.math.maxInt(usize);
    var flt_count: usize = 0;
    var flt_first: usize = std.math.maxInt(usize);
    var compound_count: usize = 0;
    var compound_first: usize = std.math.maxInt(usize);

    for (cells, 0..) |cell, idx| {
        const ref = self.refOf(cell);
        const inner_ref = if (self.engine.optionalInner(ref)) |inner| blk: {
            if (self.engine.isUnconstrained(inner)) continue; // bare null (`_`)
            break :blk inner;
        } else ref;

        if (self.engine.peekConcrete(inner_ref)) |id| {
            if (id == .int) {
                int_concrete_count += 1;
                if (idx < int_first) int_first = idx;
                continue;
            }
            if (id == .decimal) {
                dec_count += 1;
                if (idx < dec_first) dec_first = idx;
                continue;
            }
            if (id == .float) {
                flt_count += 1;
                if (idx < flt_first) flt_first = idx;
                continue;
            }
            var found = false;
            for (votes.items) |*v| {
                if (v.result == .concrete and v.result.concrete == id) {
                    v.count += 1;
                    found = true;
                    break;
                }
            }
            if (!found) try votes.append(self.allocator, .{ .result = .{ .concrete = id }, .count = 1, .first = idx });
            continue;
        }
        if (self.engine.peekUnbound(inner_ref)) |info| {
            if (info.constraint.num) {
                num_lit_count += 1;
                if (idx < int_first) int_first = idx;
                continue;
            }
        }
        compound_count += 1;
        if (idx < compound_first) compound_first = idx;
    }

    // Merge ints & integer literals with the winning fractional type (`decimal` or `float`).
    const int_total = int_concrete_count + num_lit_count;
    if (dec_count > 0 or flt_count > 0 or int_total > 0) {
        if (dec_count > 0 and flt_count == 0) {
            try votes.append(self.allocator, .{ .result = .{ .concrete = .decimal }, .count = int_total + dec_count, .first = @min(int_first, dec_first) });
        } else if (flt_count > 0 and dec_count == 0) {
            try votes.append(self.allocator, .{ .result = .{ .concrete = .float }, .count = int_total + flt_count, .first = @min(int_first, flt_first) });
        } else if (dec_count > 0 and flt_count > 0) {
            const dec_beats_flt = dec_count > flt_count or (dec_count == flt_count and dec_first < flt_first);
            if (dec_beats_flt) {
                try votes.append(self.allocator, .{ .result = .{ .concrete = .decimal }, .count = int_total + dec_count, .first = @min(int_first, dec_first) });
                try votes.append(self.allocator, .{ .result = .{ .concrete = .float }, .count = flt_count, .first = flt_first });
            } else {
                try votes.append(self.allocator, .{ .result = .{ .concrete = .float }, .count = int_total + flt_count, .first = @min(int_first, flt_first) });
                try votes.append(self.allocator, .{ .result = .{ .concrete = .decimal }, .count = dec_count, .first = dec_first });
            }
        } else {
            const res: Consensus = if (int_concrete_count > 0) .{ .concrete = .int } else .numeric_var;
            try votes.append(self.allocator, .{ .result = res, .count = int_total, .first = int_first });
        }
    }

    var best: ?Vote = null;
    for (votes.items) |v| {
        if (best) |b| {
            if (v.count > b.count or (v.count == b.count and v.first < b.first)) best = v;
        } else {
            best = v;
        }
    }
    const winner = best orelse return .none;
    if (compound_count > winner.count or (compound_count == winner.count and compound_first < winner.first)) {
        return .none;
    }
    return winner.result;
}

/// The wider number type when a numeric column's cells mix int with decimal or float
/// (looking through optional cells); null when the first non-null cell is non-numeric, or
/// when cells already agree.
fn widestNumber(self: *Builder, cells: []const typed.NodeId) Error!?typed.TypeId {
    var join: ?typed.TypeId = null;
    var widened = false;
    for (cells) |cell| {
        const ref = self.refOf(cell);
        const concrete = self.engine.peekConcrete((self.engine.optionalInner(ref)) orelse ref) orelse continue;
        if (concrete != .int and concrete != .decimal and concrete != .float) {
            if (join == null) return null;
            continue;
        }
        if (join) |previous| {
            if (numericJoin(previous, concrete)) |wider| {
                join = wider;
                widened = true;
            }
        } else join = concrete;
    }
    return if (widened) join else null;
}

/// Fits a checked cell to its column: unification, then the numeric and view coercions an
/// argument gets, or the optional wrap. Null means the cell does not belong to the column.
/// Checks one cell against `target` without reporting diagnostics; caller handles mismatches.
fn fitCell(self: *Builder, target: ColumnTarget, cell: typed.NodeId) Error!?typed.NodeId {
    const actual = self.refOf(cell);
    const origin = self.typed_tree.nodeOrigin(cell);
    if (target.inner != null and self.engine.optionalInner(actual) == null) {
        return self.tryCoerce(target.ref, cell, origin, .wrap_only);
    }
    if (try self.tryUnify(target.ref, actual)) return cell;
    return self.tryCoerce(target.ref, cell, origin, .none);
}

/// A string column accepts any scalar literal token as its raw source text (`core.Node.cellText`)
/// instead of setting the row aside. Null never widens, and a negated number is an expression.
fn widenCellToText(self: *Builder, target: ColumnTarget, core_cell: core.NodeId) Error!?typed.NodeId {
    const text = self.core_tree.node(core_cell).cellText() orelse return null;
    if (self.engine.peekConcrete(target.inner orelse target.ref) != .string) return null;
    const origin = self.core_tree.nodeOrigin(core_cell);
    const widened = try self.addTyped(typed.literalNode(text), origin, try self.engine.concrete(.string));
    if (target.inner == null) return widened;
    return try self.addTyped(.{ .tag = .wrap_cast, .a = widened }, origin, target.ref);
}

/// A table cell against its column type. A headerless core .table (column count 0) is a
/// nested sub-table: the parser emits exactly this for a ( ... ) cell of a table-annotated
/// column (so the nested-vs-computed decision is already made); anything else is an ordinary cell.
fn checkCell(self: *Builder, cell: core.NodeId, column_ref: infer.Ref, origin: Atom) Error!typed.NodeId {
    const node = self.core_tree.node(cell);
    if (node.tag == .table and node.table(self.core_tree).columnCount() == 0) {
        return checkNestedCell(self, node, column_ref, origin);
    }
    return self.checkNode(cell);
}

/// Shapes a nested cell's flat values row-major by the column's sub-table type, checking each
/// against its sub-column (recursing for deeper nests). An empty () is an empty sub-table; the
/// typed .table carries the column's table type, so the outer unify is trivial.
fn checkNestedCell(self: *Builder, cell_node: core.Node, table_ref: infer.Ref, origin: Atom) Error!typed.NodeId {
    const row_ref = (self.engine.tableRow(table_ref)) orelse {
        try self.addDiagnostic(.type_mismatch, origin); // a nested cell needs a table-typed column
        return self.errorNode(origin);
    };
    var sub_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer sub_fields.deinit(self.allocator);
    if ((try self.engine.collectRow(row_ref, &sub_fields)) == null) return self.errorNode(origin);
    const sub_count = sub_fields.items.len;
    if (sub_count == 0) {
        try self.addDiagnostic(.type_mismatch, origin);
        return self.errorNode(origin);
    }
    const cells = cell_node.table(self.core_tree).cells;
    if (cells.len % sub_count != 0) {
        try self.addDiagnostic(.nested_table_cells_uneven, origin);
        return self.errorNode(origin);
    }

    var blocked = false;
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    for (cells, 0..) |sub_cell, index| {
        const sub_col = sub_fields.items[index % sub_count];
        const checked = try checkCell(self, sub_cell, sub_col.ref, origin);
        try children.append(self.allocator, checked);
        if (self.isErrorNode(checked)) {
            blocked = true;
            continue;
        }
    }
    if (blocked) return self.errorNode(origin);
    for (0..sub_count) |column_index| {
        var column_cells: std.ArrayList(typed.NodeId) = .empty;
        defer column_cells.deinit(self.allocator);
        var index = column_index;
        while (index < children.items.len) : (index += sub_count) {
            try column_cells.append(self.allocator, children.items[index]);
        }
        const shaped = (try shapeHomogeneousValues(self, column_cells.items, sub_fields.items[column_index].ref, origin, .type_mismatch)) orelse {
            blocked = true;
            continue;
        };
        sub_fields.items[column_index].ref = shaped;
        index = column_index;
        var row: usize = 0;
        while (index < children.items.len) : ({
            index += sub_count;
            row += 1;
        }) {
            children.items[index] = column_cells.items[row];
        }
    }
    if (blocked) return self.errorNode(origin);

    const layout = try tableLayoutExtra(self, sub_fields.items, &.{}, 0, 0);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, children.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .table, .a = range.start, .b = range.len, .c = layout }, origin, table_ref);
}

/// A table node's layout (`typed.Node.tableLayout`): the column count, schema roles, column names
/// in cells' order, then each row's source anchor. Unification may settle the node's type on
/// another written order of the same columns (`concat |A B| 1 2 |B A| 4 3`), so the cells are
/// placed by these names, never by the type's order.
fn tableLayoutExtra(
    self: *Builder,
    columns: []const infer.FieldRef,
    anchors: []const u32,
    key_lineage: u8,
    owner_lineage: u8,
) Error!u32 {
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.push(self.allocator, @intCast(columns.len));
    try handle.push(self.allocator, @as(u32, key_lineage) | (@as(u32, owner_lineage) << 8));
    for (columns) |column| try handle.push(self.allocator, column.name);
    try handle.push(self.allocator, @intCast(anchors.len / 2));
    try handle.pushSlice(self.allocator, anchors);
    return (try handle.commit(self.allocator)).start;
}

/// Finds the common storage type for a homogeneous collection slot (list element,
/// table column, or nested-table column) and preserves any implicit adaptation needed
/// by each value. Optional shaping is one-way: T may become T? inside
/// a collection, but a nullable value is never unwrapped to satisfy an explicitly
/// non-null slot.
pub fn shapeHomogeneousValues(
    self: *Builder,
    values: []typed.NodeId,
    expected: ?infer.Ref,
    origin: Atom,
    constraint_code: diagnostic.Code,
) Error!?infer.Ref {
    if (expected) |target| {
        if (self.engine.optionalInner(target)) |inner| {
            return try shapeOptionalValues(self, values, target, inner, origin, constraint_code);
        }

        var blocked = false;
        for (values) |*value| {
            if (try self.checkAgainst(target, value.*, origin, constraint_code, false)) |adapted| {
                value.* = adapted;
            } else {
                blocked = true;
            }
        }
        return if (blocked) null else target;
    }

    // A mixed view collection absorbs its text leaves before choosing a fresh homogeneous
    // type. This is especially important for logical-type-preserving presentation decorators:
    // `bold "Title"` remains a string until the surrounding [view] boundary consumes it.
    if (try viewAbsorbable(self, values) and !try sameTypedTables(self, values)) {
        return shapeHomogeneousValues(self, 
            values,
            try self.engine.concrete(.view),
            origin,
            constraint_code,
        );
    }

    const has_optional = try anyOptional(self, values);
    if (!has_optional) {
        const target = try self.engine.fresh(.none);
        if (try widestNumber(self, values)) |widest| {
            _ = try self.tryUnify(target, try self.engine.concrete(widest));
        }
        var blocked = false;
        for (values) |*value| {
            if (try self.checkAgainst(target, value.*, origin, constraint_code, false)) |adapted| {
                value.* = adapted;
            } else {
                blocked = true;
            }
        }
        return if (blocked) null else target;
    }

    const inner = try self.engine.fresh(.none);
    if (try widestNumber(self, values)) |widest| {
        _ = try self.tryUnify(inner, try self.engine.concrete(widest));
    }
    const target = try self.engine.optionalOf(inner);
    return try shapeOptionalValues(self, values, target, inner, origin, constraint_code);
}

/// Whether a collection of values is a mixed view collection: at least one structural view
/// (a view, a chart, a table, a list of views) and nothing that cannot absorb into :view.
fn viewAbsorbable(self: *Builder, values: []const typed.NodeId) Error!bool {
    var has_structural_view = false;
    var all_view_absorbable = values.len > 0;
    for (values) |value| {
        const value_ref = self.refOf(value);
        if ((self.engine.tableRow(value_ref)) != null) {
            has_structural_view = true;
            continue;
        }
        if (self.engine.listElem(value_ref)) |elem| {
            const elem_id = self.engine.peekConcrete(elem) orelse {
                all_view_absorbable = false;
                continue;
            };
            switch (elem_id) {
                .view => has_structural_view = true,
                .string, .email, .url => {},
                else => all_view_absorbable = false,
            }
            continue;
        }
        const id = self.engine.peekConcrete(value_ref) orelse {
            all_view_absorbable = false;
            continue;
        };
        switch (id) {
            .view, .chart => has_structural_view = true,
            .string, .email, .url => {},
            else => all_view_absorbable = false,
        }
    }
    return has_structural_view and all_view_absorbable;
}

/// Whether every value is a table and all their row types can unify with one another.
/// Such a list keeps its table type (`[nov dec]` is a `[|...|]` that `concat` joins) and
/// becomes `[view]` only where a view is expected. Tables of different shapes are a mixed
/// view collection.
fn sameTypedTables(self: *Builder, values: []const typed.NodeId) Error!bool {
    if (values.len == 0) return false;
    for (values) |value| {
        if (self.engine.tableRow(self.refOf(value)) == null) return false;
    }
    // Probe compatibility under a temporary snapshot so open rows or type variables are
    // neither mutated nor defaulted by the check.
    const snap = self.engine.snapshot();
    defer self.engine.rollback(snap);
    const first = self.refOf(values[0]);
    for (values[1..]) |value| {
        self.engine.unify(first, self.refOf(value)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
    }
    return true;
}

fn anyOptional(self: *Builder, values: []const typed.NodeId) Error!bool {
    for (values) |value| {
        if (self.engine.optionalInner(self.refOf(value))) |_| return true;
    }
    return false;
}

fn shapeOptionalValues(
    self: *Builder,
    values: []typed.NodeId,
    target: infer.Ref,
    inner: infer.Ref,
    origin: Atom,
    constraint_code: diagnostic.Code,
) Error!?infer.Ref {
    var blocked = false;
    for (values) |*value| {
        const actual = self.refOf(value.*);
        if (self.isBlocked(actual)) {
            blocked = true;
            continue;
        }
        if (self.engine.optionalInner(actual)) |actual_inner| {
            if (!try check_match.unifyRefsWithCode(self, inner, actual_inner, origin, constraint_code)) blocked = true;
            continue;
        }
        if (try self.checkAgainst(inner, value.*, origin, constraint_code, false)) |adapted| {
            value.* = try self.addTyped(.{ .tag = .wrap_cast, .a = adapted }, self.typed_tree.nodeOrigin(adapted), target);
        } else {
            blocked = true;
        }
    }
    return if (blocked) null else target;
}
