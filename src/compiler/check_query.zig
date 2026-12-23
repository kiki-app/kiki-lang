//! Checking the query verbs: column reads, filter and select, reshape, group, running,
//! aggregate, embed and lookup, flatten and sort keys. These are methods of the checker's
//! `Builder`, kept apart from check.zig because together they are a language of their own.

const std = @import("std");
const check_match = @import("check_match.zig");
const check_projection = @import("check_projection.zig");
const check_table = @import("check_table.zig");
const check = @import("check.zig");

const Builder = check.Builder;
const type_abi = @import("../runtime/type_abi.zig");
const value_format = @import("../runtime/value_format.zig");
const diagnostic = @import("diagnostic.zig");
const chart_mod = @import("chart.zig");
const AggResult = check.AggResult;
const sym = @import("../base/symbol.zig");
const reducerSymbol = check.reducerSymbol;
const Atom = check.Atom;
const Error = check.Error;
const symbol_table = @import("../base/symbol_table.zig");
const typed = @import("../ir/typed.zig");
const infer = @import("infer.zig");
const obj_mod = @import("../runtime/object.zig");
const core = @import("../ir/core.zig");
const RowScope = check.RowScope;

/// Checks a chart spec record: chart-level and layer-level options evaluate in the enclosing
/// scope (so interpolated titles/labels read document bindings without capturing columns or
/// isolating effects), while data channels evaluate inside the table's row scope.
fn checkChartSpec(
    self: *Builder,
    verb: sym.Symbol,
    node_id: core.NodeId,
    row_value: typed.NodeId,
    row_ref: infer.Ref,
) Error!typed.NodeId {
    if (verb != .compose) {
        return checkChartLayerRecord(self, node_id, verb, true, row_value, row_ref);
    }
    const node = self.core_tree.node(node_id);
    if (node.tag != .record) return self.checkNode(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    if (node.rowTail() != core.missing_node) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return self.errorNode(origin);
    }
    const rec = node.record(self.core_tree);
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    var blocked = false;

    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const symbol = field.symbol;
        const field_origin = if (field.value == core.missing_node) origin else self.core_tree.nodeOrigin(field.value);
        const name = self.symbols.name(symbol);
        const name_id = if (symbol == 0) 0 else try self.types.internName(name);
        const value = if (self.core_tree.isPun(field.value))
            try self.checkName(symbol, field_origin)
        else if (chart_mod.isChartOption(name))
            try self.checkNode(field.value)
        else
            try checkChartLayerRecord(self, field.value, chart_mod.markForName(chart_mod.baseMarkName(name)), false, row_value, row_ref);

        try children.append(self.allocator, value);
        if (self.isErrorNode(value)) {
            blocked = true;
            continue;
        }
        if (name_id != 0) {
            for (fields.items) |existing| {
                if (existing.name == name_id) {
                    try self.addDiagnosticFull(.duplicate_field, field_origin, .{ .symbol = symbol }, null);
                    blocked = true;
                    break;
                }
            }
        }
        try fields.append(self.allocator, .{ .name = name_id, .ref = self.refOf(value) });
    }
    if (blocked) return self.errorNode(origin);

    return self.addTypedRecord(children.items, fields.items, origin, try self.engine.recordOf(fields.items));
}

fn checkChartLayerRecord(
    self: *Builder,
    node_id: core.NodeId,
    mark: ?sym.Symbol,
    allow_options: bool,
    row_value: typed.NodeId,
    row_ref: infer.Ref,
) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    if (node.tag != .record) return self.checkNode(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    if (node.rowTail() != core.missing_node) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return self.errorNode(origin);
    }
    const rec = node.record(self.core_tree);
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    var blocked = false;

    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const symbol = field.symbol;
        const field_origin = if (field.value == core.missing_node) origin else self.core_tree.nodeOrigin(field.value);
        const name = self.symbols.name(symbol);
        const name_id = if (symbol == 0) 0 else try self.types.internName(name);
        const is_option = (allow_options and chart_mod.isChartOption(name)) or chart_mod.isLayerOption(mark, name);

        const value = if (is_option)
            (if (self.core_tree.isPun(field.value))
                try self.checkName(symbol, field_origin)
            else
                try self.checkNode(field.value))
        else blk: {
            const guard = try check.RowScopeGuard.begin(self, .{ .value = row_value, .row = row_ref, .is_list = false }, true);
            defer guard.end(self);
            break :blk if (self.core_tree.isPun(field.value))
                try self.checkName(symbol, field_origin)
            else
                try self.checkNode(field.value);
        };

        try children.append(self.allocator, value);
        if (self.isErrorNode(value)) {
            blocked = true;
            continue;
        }
        if (name_id != 0) {
            for (fields.items) |existing| {
                if (existing.name == name_id) {
                    try self.addDiagnosticFull(.duplicate_field, field_origin, .{ .symbol = symbol }, null);
                    blocked = true;
                    break;
                }
            }
        }
        try fields.append(self.allocator, .{ .name = name_id, .ref = self.refOf(value) });
    }
    if (blocked) return self.errorNode(origin);

    return self.addTypedRecord(children.items, fields.items, origin, try self.engine.recordOf(fields.items));
}

/// Resolves a bare name to a column of a query verb's row: a field_get_name on the row,
/// extending the (possibly open) row through the same scoped-labels rewrite as .field.
pub fn checkColumn(self: *Builder, scope: RowScope, symbol: symbol_table.SymbolId, origin: Atom) Error!typed.NodeId {
    const name_id = try self.types.internName(self.symbols.name(symbol));
    const field_ty = (try self.rowFieldType(scope.row, name_id, symbol, origin)) orelse
        return self.errorNode(origin);
    return self.addTyped(.{ .tag = .load_field, .a = scope.value, .b = name_id }, origin, field_ty);
}

/// Marks a read of the query row's column as a pick: the column passes through to the result
/// under its own name (a pun, a group key, a column extend, drop or running seeds). The mark,
/// `load_field` c = 1, is what lets a reader follow a column through a query
/// (workspace/column_uses.zig); evaluation ignores it. Anything else is left alone.
pub fn markPick(self: *Builder, node_id: typed.NodeId) void {
    if (node_id == typed.missing_node or self.lexical.row_scopes.items.len == 0) return;
    const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
    const node = &self.typed_tree.nodes.items[node_id];
    if (node.tag == .load_field and node.a == scope.value) node.c = 1;
}

/// A query verb. The table fixes the row type R; the spec is checked under a row scope so
/// bare names resolve to R's columns. filter keeps the row ([R]), select projects to
/// a new row from its record body, sort keeps the row. group produces a table of named rows.
pub fn checkQuery(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const q = node.query(self.core_tree);
    const verb: sym.Symbol = @fromBackingInt(q.verb);

    const raw_table = if (verb == .@"<present-table>" and self.core_tree.node(q.table).tag == .table and q.specs.len == 1)
        try self.unbrandTable(try check_table.checkDecoratedTable(self, q.table, q.specs[0]))
    else
        try self.unbrandTable(try self.checkNode(q.table));
    const table = if (verb == .select or verb == .extend)
        try self.unbrandRecord(raw_table)
    else
        raw_table;
    const table_ref = self.refOf(table);
    if (self.isBlocked(table_ref)) return self.errorNode(origin);

    const SubjectKind = enum { table, list, record };
    var subject_kind: SubjectKind = .table;
    const row_ref = blk: {
        if (self.engine.tableRow(table_ref)) |r| break :blk r;
        if (self.engine.listElem(table_ref)) |r| {
            subject_kind = .list;
            break :blk r;
        }
        if (self.engine.recordFields(table_ref) != null) {
            subject_kind = .record;
            break :blk table_ref;
        }
        // When the subject is still an unbound type variable (e.g. a lambda parameter in
        // `fn xs -> xs |> filter $ > 3` or `($ |> filter $ > 3)`), infer a list when the verb
        // uses list-element syntax (`$`, bare `sort`, or operand-less `aggregate`), and a table
        // when it names columns.
        if (inferAsList(self, verb, q.specs)) {
            const elem = try self.engine.fresh(.none);
            if (try self.tryUnify(table_ref, try self.engine.listOf(elem))) {
                subject_kind = .list;
                break :blk elem;
            }
        }
        const r = try self.engine.openRecordOf(&.{}, try self.engine.fresh(.none));
        if (!try self.tryUnify(table_ref, try self.engine.tableOf(r))) {
            try self.addDiagnostic(.type_mismatch, origin);
            return self.errorNode(origin);
        }
        break :blk r;
    };
    const is_table = subject_kind == .table;

    const row_value = try self.addTyped(.{ .tag = .name_ref, .a = typed.missing_node, .b = sym.Symbol.@"$row".value() }, origin, row_ref);
    const is_chart = chart_mod.isChartVerb(verb);
    const isolate_frame = subject_kind != .record and verb != .embed and verb != .lookup and verb != .flatten and verb != .distinct and verb != .reverse;
    // Chart specs check channel expressions inside the row scope and chart/layer options outside it.
    const row_guard: ?check.RowScopeGuard = if (is_chart)
        null
    else
        try check.RowScopeGuard.begin(self, .{ .value = row_value, .row = row_ref, .is_list = subject_kind == .list }, isolate_frame);
    defer if (row_guard) |g| g.end(self);
    try self.ide.scopes.append(self.allocator, .{ .origin = origin, .kind = .row, .row_value = row_value });

    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    try children.append(self.allocator, table);

    const result_ref = switch (verb) {
        .compose, .bar, .line, .point, .area, .histogram, .density, .heatmap, .box, .pie, .band, .rule => res: {
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            const spec = try checkChartSpec(self, verb, q.specs[0], row_value, row_ref);
            if (self.isErrorNode(spec)) return self.errorNode(origin);
            if (!try chart_mod.validateChartSpec(self, verb, spec, origin, row_ref)) return self.errorNode(origin);
            try children.append(self.allocator, spec);
            break :res try self.engine.concrete(.chart);
        },
        .filter => res: {
            var pred = try self.checkNode(q.specs[0]);
            if (self.isErrorNode(pred)) return self.errorNode(origin);
            pred = (try self.checkAgainst(self.bool_ref, pred, self.core_tree.nodeOrigin(q.specs[0]), .expected_bool_operand, false)) orelse
                return self.errorNode(origin);
            try children.append(self.allocator, pred);
            break :res table_ref;
        },
        .@"drop-null" => res: {
            if (subject_kind == .list) {
                if (q.specs.len != 0) {
                    try self.addDiagnostic(.unsupported_query, origin);
                    return self.errorNode(origin);
                }
                const inner = self.engine.optionalInner(row_ref) orelse row_ref;
                break :res try self.engine.listOf(inner);
            }
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            if (q.specs.len == 0) {
                try self.addDiagnostic(.select_needs_column, origin);
                return self.errorNode(origin);
            }
            var target_names: std.ArrayList(typed.NameId) = .empty;
            defer target_names.deinit(self.allocator);
            for (q.specs) |col_id| {
                const col_origin = self.core_tree.nodeOrigin(col_id);
                const col = try self.checkNode(col_id);
                if (self.isErrorNode(col)) return self.errorNode(origin);
                const col_node = self.typed_tree.node(col);
                if (col_node.tag != .load_field or col_node.a != row_value) {
                    try self.addDiagnostic(.unsupported_query, col_origin);
                    return self.errorNode(origin);
                }
                try children.append(self.allocator, col);
                try target_names.append(self.allocator, col_node.b);
            }
            var in_fields: std.ArrayList(infer.FieldRef) = .empty;
            defer in_fields.deinit(self.allocator);
            const tail = (try self.engine.collectRow(row_ref, &in_fields)) orelse {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            };
            if (tail != .closed) {
                try self.addDiagnostic(.projection_open_row, origin);
                return self.errorNode(origin);
            }
            var out_fields: std.ArrayList(infer.FieldRef) = .empty;
            defer out_fields.deinit(self.allocator);
            for (in_fields.items) |field| {
                var narrowed = field.ref;
                for (target_names.items) |name_id| {
                    if (field.name == name_id) {
                        if (self.engine.optionalInner(narrowed)) |inner| narrowed = inner;
                        break;
                    }
                }
                try out_fields.append(self.allocator, .{ .name = field.name, .ref = narrowed });
            }
            const out_row = try self.engine.recordOf(out_fields.items);
            break :res try self.engine.tableOf(out_row);
        },
        .sort => res: {
            if (q.specs.len > 64) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            for (q.specs) |key_id| {
                const key = try checkSortKey(self, key_id);
                if (self.isErrorNode(key)) return self.errorNode(origin);
                try children.append(self.allocator, key);
            }
            // A bare `sort` on a list orders by the elements themselves; on a table it is a
            // gap to fill, as a bare `select` is.
            if (children.items.len == 1) {
                if (subject_kind == .list) {
                    if (!try requireOrderableKey(self, row_value, origin)) return self.errorNode(origin);
                    try children.append(self.allocator, row_value);
                } else {
                    try self.addDiagnostic(.sort_needs_column, origin);
                    return self.errorNode(origin);
                }
            }
            break :res table_ref;
        },
        .board, .calendar => res: {
            // Board and calendar views wrap a table into a `:view` with an axis column: a
            // choice-admissible scalar/variant for board lanes, a date for calendar days.
            const diag: diagnostic.Code = if (verb == .board) .board_group_not_column else .calendar_date_not_column;
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            if (q.specs.len != 1) {
                try self.addDiagnostic(diag, origin);
                return self.errorNode(origin);
            }
            const column = try self.checkNode(q.specs[0]);
            if (self.isErrorNode(column)) return self.errorNode(origin);
            const column_node = self.typed_tree.node(column);
            const column_ref = self.refOf(column);
            const inner = (self.engine.optionalInner(column_ref)) orelse column_ref;
            const axis_ok = if (verb == .calendar)
                try self.tryUnify(inner, try self.engine.concrete(.date))
            else blk: {
                const resolved = try self.engine.resolveFresh(inner, .default);
                break :blk value_format.isChoiceAdmissible(self.types, resolved);
            };
            if (column_node.tag != .load_field or column_node.a != row_value or !axis_ok) {
                try self.addDiagnostic(diag, self.core_tree.nodeOrigin(q.specs[0]));
                return self.errorNode(origin);
            }
            try children.append(self.allocator, column);
            break :res try self.engine.concrete(.view);
        },
        .table => res: {
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            if (q.specs.len > 0) {
                if (self.isEmptyRecord(q.specs[0])) {
                    try self.addDiagnostic(.select_needs_column, origin);
                    return self.errorNode(origin);
                }
                const rec = try check_projection.checkProjection(self, q.specs[0], .view_table);
                if (self.isErrorNode(rec)) return self.errorNode(origin);
                try children.append(self.allocator, rec);
            }
            break :res try self.engine.concrete(.view);
        },
        .select, .extend, .@"<present-table>" => res: {
            // A list has no named columns to project; map is its single-column transform.
            // A single record supports `select` and `extend`, returning a record.
            const is_record = subject_kind == .record;
            if (!is_table and !(is_record and verb != .@"<present-table>")) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            // A table or record projection needs at least one field; a bare verb is a gap to fill.
            if (q.specs.len == 0 or self.isEmptyRecord(q.specs[0])) {
                try self.addDiagnostic(if (verb == .extend) .extend_needs_field else .select_needs_column, origin);
                return self.errorNode(origin);
            }
            const mode: Builder.ProjectionMode = if (is_record)
                (if (verb == .extend) .record_extend else .record_select)
            else
                (if (verb == .extend) .extend else .select);
            const rec = try check_projection.checkProjection(self, q.specs[0], mode);
            if (self.isErrorNode(rec)) return self.errorNode(origin);
            try children.append(self.allocator, rec);
            if (verb == .@"<present-table>" and
                !try check_match.unifyOrPair(self, row_ref, self.refOf(rec), origin))
            {
                return self.errorNode(origin);
            }
            if (verb == .@"<present-table>") {
                try check_table.checkColumnRules(self, table, rec);
                // A decorated header presents the literal's own column: a pick under its
                // decoration.
                for (self.typed_tree.extras(check_table.projectionRecord(self, rec))) |field| markPick(self, check_projection.typedPresentationOperand(self, field));
            }
            break :res if (is_record) self.refOf(rec) else try self.engine.tableOf(self.refOf(rec));
        },
        .map => res: {
            const elem = try self.checkNode(q.specs[0]);
            if (self.isErrorNode(elem)) return self.errorNode(origin);
            try children.append(self.allocator, elem);
            break :res try self.engine.listOf(self.refOf(elem));
        },
        .aggregate => res: {
            if (q.specs.len == 0) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            const agg = (try checkAggregate(self, q.specs[0], origin)) orelse
                return self.errorNode(origin);
            try children.append(self.allocator, agg.node);
            break :res agg.result_ref;
        },
        .group => res: {
            const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
            const grp = (try checkGroup(self, scope, q.specs[0], origin)) orelse
                return self.errorNode(origin);
            try children.append(self.allocator, grp.node);
            break :res try self.engine.tableOf(grp.record_ref);
        },
        .running => res: {
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            if (q.specs.len == 0 or self.isEmptyRecord(q.specs[0])) {
                try self.addDiagnostic(.extend_needs_field, origin);
                return self.errorNode(origin);
            }
            const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
            const running_row = (try checkRunning(self, scope, q.specs[0], &children, origin)) orelse
                return self.errorNode(origin);
            break :res try self.engine.tableOf(running_row);
        },
        .reshape => res: {
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
            const shaped = (try checkReshape(self, scope, q.specs, &children, origin)) orelse
                return self.errorNode(origin);
            break :res try self.engine.tableOf(shaped);
        },
        .flatten => res: {
            if (subject_kind == .list) {
                if (self.engine.listElem(row_ref) != null or (try self.tableRowOf(row_ref)) != null) {
                    break :res row_ref;
                }
                const elem = try self.engine.listOf(try self.engine.fresh(.none));
                if (!try self.tryUnify(row_ref, elem)) {
                    try self.addDiagnostic(.unsupported_query, origin);
                    return self.errorNode(origin);
                }
                break :res row_ref;
            }
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            const out_row = (try checkFlatten(self, row_ref, origin)) orelse
                return self.errorNode(origin);
            break :res try self.engine.tableOf(out_row);
        },
        .distinct, .reverse => table_ref, // dedup / reorder rows; the container type is unchanged

        .embed, .lookup => res: {
            if (!is_table) {
                try self.addDiagnostic(.unsupported_query, origin);
                return self.errorNode(origin);
            }
            const mode: JoinMode = if (verb == .lookup) .lookup else .embed;
            const out_row = (try checkEmbed(self, mode, row_ref, q.specs, &children, origin)) orelse
                return self.errorNode(origin);
            break :res try self.engine.tableOf(out_row);
        },
        else => {
            try self.addDiagnostic(.unsupported_query, origin);
            return self.errorNode(origin);
        },
    };

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, children.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{
        .tag = .query,
        .a = range.start,
        .b = range.len,
        .c = if (verb == .@"<present-table>") sym.Symbol.select.value() else q.verb,
    }, origin, result_ref);
}

fn inferAsList(self: *const Builder, verb: sym.Symbol, specs: []const core.NodeId) bool {
    return switch (verb) {
        .filter, .map, .group => coreSpecsMentionRowHole(self, specs),
        .sort => specs.len == 0 or coreSpecsMentionRowHole(self, specs),
        .aggregate => blk: {
            if (specs.len == 0) break :blk false;
            const spec = self.core_tree.node(specs[0]);
            // Bare reducer without a column operand (e.g. `xs |> aggregate sum`), except `count`
            // which is valid bare on tables too.
            if (spec.tag == .name_ref and !std.mem.eql(u8, self.symbols.name(spec.nameRef()), "count")) {
                break :blk true;
            }
            break :blk coreSpecsMentionRowHole(self, specs);
        },
        else => false,
    };
}

fn coreSpecsMentionRowHole(self: *const Builder, specs: []const core.NodeId) bool {
    for (specs) |spec| {
        if (coreNodeMentionsRowHole(self, spec)) return true;
    }
    return false;
}

fn coreNodeMentionsRowHole(self: *const Builder, node_id: core.NodeId) bool {
    if (node_id == core.missing_node) return false;
    const node = self.core_tree.node(node_id);
    return switch (node.tag) {
        .name_ref => std.mem.eql(u8, self.symbols.name(node.nameRef()), "$0"),
        .query => coreNodeMentionsRowHole(self, node.query(self.core_tree).table),
        .binary => coreNodeMentionsRowHole(self, node.binary().lhs) or coreNodeMentionsRowHole(self, node.binary().rhs),
        .unary => coreNodeMentionsRowHole(self, node.unary().operand),
        .field_access => coreNodeMentionsRowHole(self, node.fieldAccess().receiver),
        .index_access => coreNodeMentionsRowHole(self, node.indexAccess().receiver),
        .slice_access => coreNodeMentionsRowHole(self, node.sliceAccess().receiver),
        .apply => blk: {
            const parts = node.apply(self.core_tree);
            if (coreNodeMentionsRowHole(self, parts.callee)) break :blk true;
            for (parts.args) |arg| {
                if (coreNodeMentionsRowHole(self, arg)) break :blk true;
            }
            break :blk false;
        },
        .@"if", .list, .string, .scope => blk: {
            for (self.core_tree.extra.slice(node.range())) |child| {
                if (coreNodeMentionsRowHole(self, child)) break :blk true;
            }
            break :blk false;
        },
        .record => blk: {
            const rec = node.record(self.core_tree);
            for (0..rec.count()) |i| {
                if (coreNodeMentionsRowHole(self, rec.get(i).value)) break :blk true;
            }
            break :blk false;
        },
        .binding => coreNodeMentionsRowHole(self, node.binding().value),
        .column_seed => coreNodeMentionsRowHole(self, node.a),
        .@"fn" => coreNodeMentionsRowHole(self, node.func(self.core_tree).body),
        else => false,
    };
}

fn checkReshape(
    self: *Builder,
    scope: RowScope,
    specs: []const core.NodeId,
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
) Error!?infer.Ref {
    var spread_pos: ?usize = null;
    var unpivot_pos: ?usize = null;
    for (specs, 0..) |spec, i| switch (self.core_tree.node(spec).tag) {
        .reshape_spread => {
            if (spread_pos != null or unpivot_pos != null) {
                try self.addDiagnostic(.unsupported_query, origin);
                return null;
            }
            spread_pos = i;
        },
        .reshape_unpivot => {
            if (spread_pos != null or unpivot_pos != null) {
                try self.addDiagnostic(.unsupported_query, origin);
                return null;
            }
            unpivot_pos = i;
        },
        else => {},
    };
    if (spread_pos != null) return checkReshapePivot(self, scope, specs, children, origin, spread_pos.?);
    if (unpivot_pos != null) return checkReshapeUnpivot(self, scope, specs, children, origin, unpivot_pos.?);
    try self.addDiagnostic(.unsupported_query, origin);
    return null;
}

fn checkReshapePivot(
    self: *Builder,
    scope: RowScope,
    specs: []const core.NodeId,
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
    spread_pos: usize,
) Error!?infer.Ref {
    if (spread_pos + 2 != specs.len) {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    var out_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer out_fields.deinit(self.allocator);
    for (specs[0..spread_pos]) |spec| {
        const node = self.core_tree.node(spec);
        const spec_origin = self.core_tree.nodeOrigin(spec);
        if (node.tag != .name_ref) {
            try self.addDiagnostic(.unsupported_query, spec_origin);
            return null;
        }
        const key = try checkColumn(self, scope, node.nameRef(), spec_origin);
        if (self.isErrorNode(key)) return null;
        if (!try requireKernelKey(self, self.refOf(key), spec_origin, .unsupported_query, false)) return null;
        const name_id = try self.types.internName(self.symbols.name(node.nameRef()));
        if (fieldRefByName(out_fields.items, name_id) != null) {
            try self.addDiagnosticFull(.duplicate_field, spec_origin, .{ .symbol = node.nameRef() }, null);
            return null;
        }
        try children.append(self.allocator, key);
        try out_fields.append(self.allocator, .{
            .name = name_id,
            .ref = self.refOf(key),
        });
    }

    const spread_origin = self.core_tree.nodeOrigin(specs[spread_pos]);
    const spread = self.core_tree.node(specs[spread_pos]);
    const spread_col = try checkColumn(self, scope, spread.a, spread_origin);
    if (self.isErrorNode(spread_col)) return null;
    if (!try requireKernelKey(self, self.refOf(spread_col), spread_origin, .unsupported_query, false) or
        try isKernelVariant(self, self.refOf(spread_col)))
    {
        try self.addDiagnostic(.unsupported_query, spread_origin);
        return null;
    }
    try children.append(self.allocator, try self.addTyped(.{
        .tag = .reshape_spread,
        .a = spread_col,
        .b = spread.a,
    }, spread_origin, self.refOf(spread_col)));

    const agg_spec = specs[spread_pos + 1];
    const agg_node = self.core_tree.node(agg_spec);
    if (agg_node.tag != .binding) {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    const agg = (try checkAggregate(self, agg_node.binding().value, self.core_tree.nodeOrigin(agg_spec))) orelse
        return null;
    const agg_operand = self.typed_tree.node(agg.node).unary();
    if (agg_operand == typed.missing_node or
        self.typed_tree.node(agg_operand).tag != .load_field or
        self.typed_tree.node(agg_operand).a != scope.value)
    {
        try self.addDiagnostic(.unsupported_query, self.core_tree.nodeOrigin(agg_spec));
        return null;
    }
    try children.append(self.allocator, agg.node);
    return try self.engine.openRecordOf(out_fields.items, try self.engine.freshDynamicTail());
}

fn checkReshapeUnpivot(
    self: *Builder,
    scope: RowScope,
    specs: []const core.NodeId,
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
    unpivot_pos: usize,
) Error!?infer.Ref {
    if (unpivot_pos + 1 != specs.len) {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    var out_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer out_fields.deinit(self.allocator);
    for (specs[0..unpivot_pos]) |spec| {
        const node = self.core_tree.node(spec);
        const spec_origin = self.core_tree.nodeOrigin(spec);
        if (node.tag != .name_ref) {
            try self.addDiagnostic(.unsupported_query, spec_origin);
            return null;
        }
        const key = try checkColumn(self, scope, node.nameRef(), spec_origin);
        if (self.isErrorNode(key)) return null;
        const name_id = try self.types.internName(self.symbols.name(node.nameRef()));
        if (fieldRefByName(out_fields.items, name_id) != null) {
            try self.addDiagnosticFull(.duplicate_field, spec_origin, .{ .symbol = node.nameRef() }, null);
            return null;
        }
        try children.append(self.allocator, key);
        try out_fields.append(self.allocator, .{
            .name = name_id,
            .ref = self.refOf(key),
        });
    }

    const unp_origin = self.core_tree.nodeOrigin(specs[unpivot_pos]);
    const unp_node = self.core_tree.node(specs[unpivot_pos]);
    const unp = unp_node.reshapeUnpivot(self.core_tree);
    if (unp.columns.len == 0) {
        try self.addDiagnostic(.unsupported_query, unp_origin);
        return null;
    }
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.push(self.allocator, unp.value);

    var value_ref: ?infer.Ref = null;
    for (unp.columns) |col_node_id| {
        const col_node = self.core_tree.node(col_node_id);
        if (col_node.tag != .name_ref) {
            try self.addDiagnostic(.unsupported_query, self.core_tree.nodeOrigin(col_node_id));
            return null;
        }
        const col = try checkColumn(self, scope, col_node.nameRef(), self.core_tree.nodeOrigin(col_node_id));
        if (self.isErrorNode(col)) return null;
        if (value_ref) |existing| {
            if (!try self.tryUnify(existing, self.refOf(col))) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(col_node_id));
                return null;
            }
        } else {
            value_ref = self.refOf(col);
        }
        try handle.push(self.allocator, col);
    }
    const axis_name = try self.types.internName(self.symbols.name(unp.axis));
    const value_name = try self.types.internName(self.symbols.name(unp.value));
    if (fieldRefByName(out_fields.items, axis_name) != null) {
        try self.addDiagnosticFull(.duplicate_field, unp_origin, .{ .symbol = unp.axis }, null);
        return null;
    }
    if (axis_name == value_name or fieldRefByName(out_fields.items, value_name) != null) {
        try self.addDiagnosticFull(.duplicate_field, unp_origin, .{ .symbol = unp.value }, null);
        return null;
    }
    const range = try handle.commit(self.allocator);
    const val_ref = value_ref.?;
    try children.append(self.allocator, try self.addTyped(.{
        .tag = .reshape_unpivot,
        .a = range.start,
        .b = range.len,
        .c = unp.axis,
    }, unp_origin, val_ref));
    try out_fields.append(self.allocator, .{
        .name = axis_name,
        .ref = try self.engine.concrete(.string),
    });
    try out_fields.append(self.allocator, .{
        .name = value_name,
        .ref = val_ref,
    });
    return try self.engine.recordOf(out_fields.items);
}

fn windowOffsetOf(
    self: *const Builder,
    spec: core.NodeId,
) ?struct { reducer: obj_mod.Reducer, operand: core.NodeId, offset: u32 } {
    const node = self.core_tree.node(spec);
    if (node.tag != .apply) return null;
    const parts = node.apply(self.core_tree);
    if (parts.args.len != 1 and parts.args.len != 2) return null;
    const callee = self.core_tree.node(parts.callee);
    if (callee.tag != .name_ref) return null;
    const name = self.symbols.name(callee.nameRef());
    const reducer: obj_mod.Reducer = if (std.mem.eql(u8, name, "lag"))
        .lag
    else if (std.mem.eql(u8, name, "lead"))
        .lead
    else
        return null;
    var offset: u32 = 1;
    if (parts.args.len == 2) {
        const k_node = self.core_tree.node(parts.args[1]);
        if (k_node.tag != .int_lit) return null;
        const k_val: i64 = @bitCast(k_node.literalBits());
        if (k_val <= 0 or k_val > 255) return null;
        offset = @intCast(k_val);
    }
    return .{ .reducer = reducer, .operand = parts.args[0], .offset = offset };
}

/// Detects a reducer application: a bare reducer name (count) or a reducer applied to one
/// operand (sum Salary). Returns the Reducer and the operand core node (missing for bare
/// count), or null when the head is not a registry reducer.
fn reducerOf(self: *Builder, spec: core.NodeId) ?struct { reducer: obj_mod.Reducer, operand: core.NodeId } {
    const node = self.core_tree.node(spec);
    switch (node.tag) {
        .name_ref => if (reducerSymbol(node.nameRef())) |r| return .{ .reducer = r, .operand = core.missing_node },
        .apply => {
            const parts = node.apply(self.core_tree);
            const callee = self.core_tree.node(parts.callee);
            if (callee.tag == .name_ref and parts.args.len == 1) {
                if (reducerSymbol(callee.nameRef())) |r| return .{ .reducer = r, .operand = parts.args[0] };
            }
        },
        else => {},
    }
    return null;
}

/// Builds a typed .aggregate node from a detected reducer: the operand is checked under the
/// row scope as a column (count -> int, sum/min/max -> the element type). The reducer tag is
/// stored in the node's `c` field for lower to read.
fn buildAggregate(
    self: *Builder,
    reducer: obj_mod.Reducer,
    operand_id: core.NodeId,
    origin: Atom,
) Error!?AggResult {
    var operand: typed.NodeId = typed.missing_node;
    var result_ref: infer.Ref = undefined;
    if (reducer == .count) {
        if (operand_id != core.missing_node) {
            operand = try self.checkNode(operand_id);
            if (self.isErrorNode(operand)) return null;
        }
        result_ref = try self.engine.concrete(.int);
    } else {
        if (operand_id == core.missing_node) {
            // Over a list the reducer folds the bare element, so a missing operand is the $ row.
            const scope: ?RowScope = if (self.lexical.row_scopes.items.len > 0)
                self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1]
            else
                null;
            if (scope == null or !scope.?.is_list) {
                try self.addDiagnostic(.unsupported_query, origin);
                return null;
            }
            operand = try self.addTyped(.{ .tag = .name_ref, .a = typed.missing_node, .b = sym.Symbol.@"$row".value() }, origin, scope.?.row);
        } else {
            operand = try self.checkNode(operand_id);
            if (self.isErrorNode(operand)) return null;
        }
        // The operand obligation per reducer: so sum Name / all Age is a clean type error
        // rather than a kernel crash. sum/product/min/max keep the element type; avg
        // yields a fractional decimal; all/any reduce a boolean column to a boolean;
        // count-distinct counts distinct non-null values of any comparable column.
        const obligation: infer.Ref = switch (reducer) {
            .sum, .avg, .product, .stddev, .variance, .median => try self.engine.fresh(.numeric),
            .min, .max => try self.engine.fresh(.comparable),
            .count_distinct => try self.engine.fresh(.equatable),
            .all, .any => self.bool_ref,
            .count, .lag, .lead => unreachable,
        };
        const operand_ref = self.refOf(operand);
        const maybe_optional = self.engine.optionalInner(operand_ref);
        const operand_inner = maybe_optional orelse operand_ref;
        if (!try self.tryUnify(operand_inner, obligation)) {
            try self.addDiagnostic(.type_mismatch, origin);
            return null;
        }
        if ((reducer == .min or reducer == .max or reducer == .count_distinct) and
            try isKernelRecordBacked(self, operand_inner))
        {
            try self.addDiagnostic(.type_mismatch, origin);
            return null;
        }
        const base_result_ref = switch (reducer) {
            .count_distinct => try self.engine.concrete(.int),
            // avg and median keep float in float and promote int/decimal to decimal. When the
            // operand is still polymorphic, constrain it to fractional so a later float caller
            // cannot silently receive decimal bits.
            .avg, .median => blk: {
                if (self.engine.peekConcrete(operand_inner)) |id| {
                    break :blk try self.engine.concrete(if (id == .float) .float else .decimal);
                }
                if (!try self.tryUnify(operand_inner, try self.engine.fresh(.fractional))) {
                    try self.addDiagnostic(.type_mismatch, origin);
                    return null;
                }
                break :blk operand_inner;
            },
            .stddev, .variance => try self.engine.concrete(.decimal),
            else => operand_inner,
        };
        result_ref = if (maybe_optional != null and reducer != .sum and reducer != .product and reducer != .count_distinct)
            try self.engine.optionalOf(base_result_ref)
        else
            base_result_ref;
    }
    const node = try self.addTyped(.{ .tag = .aggregate, .a = operand, .c = @backingInt(reducer) }, origin, result_ref);
    return .{ .node = node, .result_ref = result_ref };
}

/// An aggregate spec under the row scope: a reducer applied to a column (sum Salary), or a
/// bare count. The head must resolve to a registry reducer.
fn checkAggregate(
    self: *Builder,
    spec: core.NodeId,
    origin: Atom,
) Error!?AggResult {
    const ra = reducerOf(self, spec) orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };
    return buildAggregate(self, ra.reducer, ra.operand, origin);
}

/// A group projection: each field is a key (a bare pick or a row-scoped compute) or an
/// aggregate (name = reducer col, sugar for reducing the group's nested column). Builds a
/// typed .record of the output row (written order); aggregate fields are .aggregate nodes so
/// lower can sort/segment before the per-group reduce. Returns the record node + its row ref.
fn checkGroup(
    self: *Builder,
    scope: RowScope,
    record_id: core.NodeId,
    origin: Atom,
) Error!?struct { node: typed.NodeId, record_ref: infer.Ref } {
    const rec = self.core_tree.node(record_id).record(self.core_tree);
    if (rec.count() == 0) {
        try self.addDiagnostic(.select_needs_column, origin);
        return null;
    }
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);

    var pick_names: std.ArrayList(u32) = .empty;
    defer pick_names.deinit(self.allocator);
    var has_aggregate = false;

    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const symbol = field.symbol;
        const value_id = field.value;
        const field_origin = if (value_id == core.missing_node) origin else self.core_tree.nodeOrigin(value_id);
        var value: typed.NodeId = undefined;
        var ref: infer.Ref = undefined;
        const name_id = if (symbol == 0) 0 else try self.types.internName(self.symbols.name(symbol));
        if (name_id != 0 and fieldRefByName(fields.items, name_id) != null) {
            try self.addDiagnosticFull(.duplicate_field, field_origin, .{ .symbol = symbol }, null);
            return null;
        }
        if (self.core_tree.isPun(value_id)) {
            if (scope.is_list) {
                try self.addDiagnostic(.unsupported_query, field_origin);
                return null;
            }
            value = try checkColumn(self, scope, symbol, field_origin); // bare pick -> key column
            if (self.isErrorNode(value)) return null;
            markPick(self, value);
            ref = self.refOf(value);
            if (!try requireKernelKey(self, ref, field_origin, .unsupported_query, false)) return null;
            try pick_names.append(self.allocator, name_id);
        } else if (reducerOf(self, value_id)) |ra| {
            const agg = (try buildAggregate(self, ra.reducer, ra.operand, field_origin)) orelse return null;
            value = agg.node;
            ref = agg.result_ref;
            has_aggregate = true;
        } else {
            value = try self.checkNode(value_id); // computed key (row scalar)
            if (self.isErrorNode(value)) return null;
            ref = self.refOf(value);
            if (!try requireKernelKey(self, ref, field_origin, .unsupported_query, false)) return null;
        }
        try fields.append(self.allocator, .{ .name = name_id, .ref = ref });
        try children.append(self.allocator, value);
    }

    // A keys-only group on a table nests the non-key columns into an inner sub-table (the NF² result).
    if (!has_aggregate and !scope.is_list) {
        if (try nestField(self, scope, pick_names.items, origin)) |inner| {
            if (fieldRefByName(fields.items, inner.name) != null) {
                const inner_sym = try self.symbols.intern("inner");
                try self.addDiagnosticFull(.duplicate_field, origin, .{ .symbol = inner_sym }, null);
                return null;
            }
            try fields.append(self.allocator, .{ .name = inner.name, .ref = inner.ref });
            try children.append(self.allocator, inner.node);
        }
    }

    const record_ref = try self.engine.recordOf(fields.items);
    const node = try self.addTypedRecord(children.items, fields.items, origin, record_ref);
    return .{ .node = node, .record_ref = record_ref };
}

/// `running [keys] Name = (sum Col) ...`: every row and column of the input, plus one column
/// per reducer holding its value over the rows so far, in the table's order, restarting at
/// each change of the keys. Like `extend`, a name the row has is replaced in place and a new
/// name goes at the end. The spec's record (seeded picks and `.aggregate` nodes, in written
/// order) goes to `children`, then one pick per key. Returns the result row.
fn checkRunning(
    self: *Builder,
    scope: RowScope,
    record_id: core.NodeId,
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
) Error!?infer.Ref {
    const rec = self.core_tree.node(record_id).record(self.core_tree);
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var members: std.ArrayList(typed.NodeId) = .empty;
    defer members.deinit(self.allocator);
    if (!try check_projection.seedRowColumns(self, &fields, &members, origin)) {
        try self.addDiagnostic(.projection_open_row, origin);
        return null;
    }
    var keys: std.ArrayList(typed.NodeId) = .empty;
    defer keys.deinit(self.allocator);
    var written_names: std.ArrayList(u32) = .empty;
    defer written_names.deinit(self.allocator);
    var reducers: usize = 0;
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        if (self.core_tree.isPun(field.value)) {
            const key_origin = if (field.value == core.missing_node) origin else self.core_tree.nodeOrigin(field.value);
            const column = try checkColumn(self, scope, field.symbol, key_origin);
            if (self.isErrorNode(column)) return null;
            if (!try requireKernelKey(self, self.refOf(column), key_origin, .unsupported_query, false)) return null;
            try keys.append(self.allocator, column);
            continue;
        }
        const value_origin = self.core_tree.nodeOrigin(field.value);
        const agg = if (windowOffsetOf(self, field.value)) |wo| blk: {
            const operand = try self.checkNode(wo.operand);
            if (self.isErrorNode(operand)) return null;
            const op_ref = self.refOf(operand);
            const result_ref = if (self.engine.optionalInner(op_ref) != null)
                op_ref
            else
                try self.engine.optionalOf(op_ref);
            const node = try self.addTyped(.{
                .tag = .aggregate,
                .a = operand,
                .b = wo.offset,
                .c = @backingInt(wo.reducer),
            }, value_origin, result_ref);
            break :blk AggResult{ .node = node, .result_ref = result_ref };
        } else blk: {
            const ra = reducerOf(self, field.value) orelse {
                try self.addDiagnostic(.unsupported_query, value_origin);
                return null;
            };
            switch (ra.reducer) {
                .sum, .count, .min, .max, .avg => {},
                else => {
                    try self.addDiagnostic(.unsupported_query, value_origin);
                    return null;
                },
            }
            const res = (try buildAggregate(self, ra.reducer, ra.operand, value_origin)) orelse return null;
            if (ra.reducer == .min or ra.reducer == .max) {
                // scanSegments only scans int64 (ints + temporals), float64, and decimal.
                const inner = (self.engine.optionalInner(res.result_ref)) orelse res.result_ref;
                if (self.engine.peekConcrete(inner)) |id| {
                    const dt = type_abi.dataTypeFor(self.types, id);
                    if (dt != .int64 and dt != .float64 and dt != .decimal) {
                        try self.addDiagnostic(.unsupported_query, value_origin);
                        return null;
                    }
                }
            }
            break :blk res;
        };
        reducers += 1;
        const name_id = try self.types.internName(self.symbols.name(field.symbol));
        if (std.mem.findScalar(u32, written_names.items, name_id) != null) {
            try self.addDiagnosticFull(.duplicate_field, value_origin, .{ .symbol = field.symbol }, null);
            return null;
        }
        try written_names.append(self.allocator, name_id);
        const existing = for (fields.items, 0..) |existing, index| {
            if (existing.name == name_id) break index;
        } else null;
        if (existing) |index| {
            fields.items[index].ref = agg.result_ref;
            members.items[index] = agg.node;
        } else {
            try fields.append(self.allocator, .{ .name = name_id, .ref = agg.result_ref });
            try members.append(self.allocator, agg.node);
        }
    }
    if (reducers == 0) {
        try self.addDiagnostic(.extend_needs_field, origin);
        return null;
    }
    const record_ref = try self.engine.recordOf(fields.items);
    try children.append(self.allocator, try self.addTypedRecord(members.items, fields.items, origin, record_ref));
    try children.appendSlice(self.allocator, keys.items);
    return record_ref;
}

/// The inner nested column of a keys-only group: a .nest marker typed as a sub-table of the
/// input's non-key columns. Requires a closed (concrete) input row; an open/row-polymorphic input
/// has no fixed non-key set, so nesting is skipped (the group stays keys-only).
fn nestField(
    self: *Builder,
    scope: RowScope,
    pick_names: []const u32,
    origin: Atom,
) Error!?struct { name: u32, ref: infer.Ref, node: typed.NodeId } {
    var row_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer row_fields.deinit(self.allocator);
    const tail = (try self.engine.collectRow(scope.row, &row_fields)) orelse return null;
    switch (tail) {
        .closed => {},
        .open => return null, // open row: no fixed non-key set
    }

    var non_key: std.ArrayList(infer.FieldRef) = .empty;
    defer non_key.deinit(self.allocator);
    for (row_fields.items) |field| {
        if (std.mem.findScalar(u32, pick_names, field.name) == null) {
            try non_key.append(self.allocator, field);
        }
    }
    if (non_key.items.len == 0) return null;

    const inner_row = try self.engine.recordOf(non_key.items);
    const inner_table = try self.engine.tableOf(inner_row);
    const name = try self.types.internName("inner");
    const node = try self.addTyped(.{ .tag = .nest }, origin, inner_table);
    return .{ .name = name, .ref = inner_table, .node = node };
}

pub const JoinMode = enum { embed, lookup };

/// Checks `embed` (left nested equi-join into an `inner` sub-table) and `lookup` (left join
/// pulling the first matching right row's non-key columns as optionals; colliding names error).
/// Appends checked `t2` followed by one `(L, R)` key marker per join pair.
fn checkEmbed(
    self: *Builder,
    mode: JoinMode,
    t1_row: infer.Ref,
    specs: []const core.NodeId,
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
) Error!?infer.Ref {
    if (specs.len < 3 or specs.len % 2 == 0) { // t2 followed by >=1 (L, R) key pair
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    // Check t2 outside t1's row scope so bare names in t2's expression cannot resolve to t1's columns.
    const saved_scope = self.lexical.row_scopes.pop().?;
    const raw_t2 = blk: {
        defer self.lexical.row_scopes.appendAssumeCapacity(saved_scope);
        break :blk try self.checkNode(specs[0]);
    };
    if (self.isErrorNode(raw_t2)) return null;
    const t2 = try self.unbrandTable(raw_t2);
    const t2_row = (self.engine.tableRow(self.refOf(t2))) orelse {
        try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(specs[0]));
        return null;
    };

    var t1_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer t1_fields.deinit(self.allocator);
    var t2_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer t2_fields.deinit(self.allocator);
    const t1_tail = (try self.engine.collectRow(t1_row, &t1_fields)) orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };
    const t2_tail = (try self.engine.collectRow(t2_row, &t2_fields)) orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };
    if (t1_tail != .closed or t2_tail != .closed) {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }

    try children.append(self.allocator, t2);

    var r_names: std.ArrayList(u32) = .empty;
    defer r_names.deinit(self.allocator);
    const pair_count = (specs.len - 1) / 2;
    var p: usize = 0;
    while (p < pair_count) : (p += 1) {
        const l_node = self.core_tree.node(specs[1 + 2 * p]);
        const r_node = self.core_tree.node(specs[2 + 2 * p]);
        if (l_node.tag != .name_ref or r_node.tag != .name_ref) {
            try self.addDiagnostic(.unsupported_query, origin);
            return null;
        }
        const l_sym = l_node.nameRef();
        const r_sym = r_node.nameRef();
        const l_name = try self.types.internName(self.symbols.name(l_sym));
        const r_name = try self.types.internName(self.symbols.name(r_sym));
        const l_ref = fieldRefByName(t1_fields.items, l_name) orelse {
            try self.addDiagnosticFull(.unknown_field, origin, .{ .symbol = l_sym }, null);
            return null;
        };
        const r_ref = fieldRefByName(t2_fields.items, r_name) orelse {
            try self.addDiagnosticFull(.unknown_field, origin, .{ .symbol = r_sym }, null);
            return null;
        };
        if (!try self.tryUnify(l_ref, r_ref)) {
            try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(l_ref, .generalize),
                .rhs = try self.engine.resolveFresh(r_ref, .generalize),
            } }, null);
            return null;
        }
        if (!try requireKernelKey(self, l_ref, origin, .unsupported_query, false)) return null;
        try r_names.append(self.allocator, r_name);
        const marker = try self.addTyped(.{ .tag = .join_key, .a = l_name, .b = r_name }, origin, l_ref);
        try children.append(self.allocator, marker);
    }

    var nonkey: std.ArrayList(infer.FieldRef) = .empty;
    defer nonkey.deinit(self.allocator);
    for (t2_fields.items) |field| {
        if (std.mem.findScalar(u32, r_names.items, field.name) != null) continue; // match key dropped
        try nonkey.append(self.allocator, field);
    }

    if (mode == .lookup) {
        var out_fields: std.ArrayList(infer.FieldRef) = .empty;
        defer out_fields.deinit(self.allocator);
        try out_fields.appendSlice(self.allocator, t1_fields.items);
        for (nonkey.items) |field| {
            if (fieldRefByName(t1_fields.items, field.name) != null) {
                const symbol = try self.symbols.intern(self.types.name(field.name));
                try self.addDiagnosticFull(.lookup_column_clash, origin, .{ .symbol = symbol }, null);
                return null;
            }
            const optional = if (self.engine.optionalInner(field.ref) != null) field.ref else try self.engine.optionalOf(field.ref);
            try out_fields.append(self.allocator, .{ .name = field.name, .ref = optional });
        }
        return try self.engine.recordOf(out_fields.items);
    }

    const inner_name = try self.types.internName("inner");
    if (fieldRefByName(t1_fields.items, inner_name) != null) {
        const inner_sym = try self.symbols.intern("inner");
        try self.addDiagnosticFull(.duplicate_field, origin, .{ .symbol = inner_sym }, null);
        return null;
    }
    const inner_row = try self.engine.recordOf(nonkey.items);
    const inner_table = try self.engine.tableOf(inner_row);
    var out_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer out_fields.deinit(self.allocator);
    try out_fields.appendSlice(self.allocator, t1_fields.items);
    try out_fields.append(self.allocator, .{ .name = inner_name, .ref = inner_table });
    return try self.engine.recordOf(out_fields.items);
}

fn fieldRefByName(fields: []const infer.FieldRef, name: u32) ?infer.Ref {
    for (fields) |field| if (field.name == name) return field.ref;
    return null;
}

/// flatten un-nests one level: the single nested table column is exploded, so the result row
/// is the outer non-nested fields followed by the nested sub-table's fields. Requires a
/// closed input row with exactly one closed nested table column.
fn checkFlatten(self: *Builder, row_ref: infer.Ref, origin: Atom) Error!?infer.Ref {
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    const tail = (try self.engine.collectRow(row_ref, &fields)) orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };
    switch (tail) {
        .closed => {},
        .open => {
            try self.addDiagnostic(.unsupported_query, origin);
            return null;
        },
    }

    var nested_index: ?usize = null;
    var nested_row: infer.Ref = 0;
    for (fields.items, 0..) |field, i| {
        if (self.engine.tableRow(field.ref)) |r| {
            if (nested_index != null) { // more than one nest is ambiguous for v1
                try self.addDiagnostic(.unsupported_query, origin);
                return null;
            }
            nested_index = i;
            nested_row = r;
        }
    }
    const ni = nested_index orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };

    var out: std.ArrayList(infer.FieldRef) = .empty;
    defer out.deinit(self.allocator);
    for (fields.items, 0..) |field, i| {
        if (i != ni) try out.append(self.allocator, field);
    }
    var inner_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer inner_fields.deinit(self.allocator);
    const inner_tail = (try self.engine.collectRow(nested_row, &inner_fields)) orelse {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    };
    if (inner_tail != .closed) {
        try self.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    // The flattened row is one record: a nested column may not reuse an outer column's name.
    var collides = false;
    for (inner_fields.items) |inner| {
        if (inner.name == 0) continue;
        for (out.items) |outer| {
            if (outer.name != inner.name) continue;
            const symbol = try self.symbols.intern(self.types.name(inner.name));
            try self.addDiagnosticFull(.duplicate_field, origin, .{ .symbol = symbol }, null);
            collides = true;
        }
    }
    if (collides) return null;
    try out.appendSlice(self.allocator, inner_fields.items);
    return try self.engine.recordOf(out.items);
}

/// A sort key under the row scope. A leading - is the descending marker (not arithmetic
/// negation), so a unary neg key is checked on its operand and re-wrapped in a typed .neg
/// marker carrying the operand's type (any orderable type: -Name on a string is valid).
/// lower reads the marker as the sort direction. The key carries an ord obligation
/// (optionals sort through their inner type): so `sort <view column>` is a clean type
/// error rather than a compare-kernel crash.
fn checkSortKey(self: *Builder, key_id: core.NodeId) Error!typed.NodeId {
    const node = self.core_tree.node(key_id);
    const origin = self.core_tree.nodeOrigin(key_id);
    if (node.tag == .unary and node.unary().op == .neg) {
        const operand = try self.checkNode(node.unary().operand);
        if (self.isErrorNode(operand)) return operand;
        if (!try requireOrderableKey(self, operand, origin)) return self.errorNode(origin);
        return self.addTyped(.{ .tag = .neg, .a = operand }, origin, self.refOf(operand));
    }
    const key = try self.checkNode(key_id);
    if (self.isErrorNode(key)) return key;
    if (!try requireOrderableKey(self, key, origin)) return self.errorNode(origin);
    return key;
}

fn requireOrderableKey(self: *Builder, key: typed.NodeId, origin: Atom) Error!bool {
    return requireKernelKey(self, self.refOf(key), origin, .sort_key_not_orderable, true);
}

fn requireKernelKey(
    self: *Builder,
    key_ref: infer.Ref,
    origin: Atom,
    code: diagnostic.Code,
    orderable: bool,
) Error!bool {
    const inner = (self.engine.optionalInner(key_ref)) orelse key_ref;
    const constraint = if (orderable) infer.Constraint.comparable else infer.Constraint.equatable;
    if (!try self.tryUnify(inner, try self.engine.fresh(constraint)) or
        try isKernelRecordBacked(self, inner))
    {
        try self.addDiagnostic(code, origin);
        return false;
    }
    return true;
}

/// Whether `ref` lowers to the runtime's `.record` object-pointer storage class (lists,
/// records, tables, views, tasks) or has no column vector form (functions, widgets). Table
/// kernels (`orderVectors`, `segmentStarts`, `compareKeyTuple`) only compare scalar and
/// variant vectors.
fn isKernelRecordBacked(self: *Builder, ref: infer.Ref) Error!bool {
    const inner = (self.engine.optionalInner(ref)) orelse ref;
    if (self.engine.listElem(inner) != null) return true;
    if (self.engine.tableRow(inner) != null) return true;
    if (self.engine.recordFields(inner) != null) return true;
    if (self.engine.taskResult(inner) != null) return true;
    if (self.engine.widgetRow(inner) != null) return true;
    if (self.engine.funcParamRefs(inner) != null) return true;
    if (self.engine.peekConcrete(inner)) |id| {
        const dt = type_abi.dataTypeFor(self.types, id) orelse return true;
        return dt == .record;
    }
    return false;
}

fn isKernelVariant(self: *Builder, ref: infer.Ref) Error!bool {
    const inner = (self.engine.optionalInner(ref)) orelse ref;
    if (self.engine.peekConcrete(inner)) |id| {
        return type_abi.dataTypeFor(self.types, id) == .variant;
    }
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    return (try self.engine.collectRowOf(.variant, inner, &fields)) != null and fields.items.len > 0;
}
