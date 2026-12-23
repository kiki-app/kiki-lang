//! Physical lowering pass (`kernel` stage): lowers every embedded logical `plan.Plan` (`exec_plan`)
//! into physical `col_*` SSA ops.
//!
//! Lowering runs bottom-up (post-order over `.closure` and `exec_plan` `RowExpr` edges) so nested
//! queries inside row closures lower before their enclosing plan synthesizes column-arg wrappers.
//! Lowering is total for all verified plans: zero `exec_plan` ops survive this pass.

const std = @import("std");
const native_mod = @import("../runtime/native.zig");
const obj_mod = @import("../runtime/object.zig");
const plan_mod = @import("../ir/plan.zig");
const ssa = @import("../ir/ssa.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const Atom = @import("../base/source.zig").Atom;

const Plan = plan_mod.Plan;
const NodeId = plan_mod.NodeId;
const RowExpr = plan_mod.RowExpr;

pub fn run(
    program: *ssa.Program,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
) !void {
    const initial_funcs = program.functions.items.len;
    const visit_state = try allocator.alloc(u8, initial_funcs);
    defer allocator.free(visit_state);
    @memset(visit_state, 0);
    for (0..initial_funcs) |fi| {
        try lowerFunctionBottomUp(program, @intCast(fi), initial_funcs, visit_state, types, allocator);
    }
}

/// Post-order DFS over `.closure` and `exec_plan` `RowExpr` references (`0 = unvisited`,
/// `1 = on stack`, `2 = done`). Synthesized functions appended past `initial_funcs` are already
/// lowered because their source closures were lowered before being cloned.
fn lowerFunctionBottomUp(
    program: *ssa.Program,
    fi: u32,
    initial_funcs: usize,
    state: []u8,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
) !void {
    if (fi >= initial_funcs or state[fi] != 0) return;
    state[fi] = 1;

    var children: std.ArrayList(u32) = .empty;
    defer children.deinit(allocator);
    {
        const func = &program.functions.items[fi];
        for (func.codes.items) |op| {
            if (op.tag == .closure) {
                try children.append(allocator, op.funcIndex());
            } else if (op.tag == .exec_plan) {
                const pid = op.planId();
                if (pid < program.plans.items.len) {
                    const CollectCtx = struct {
                        list: *std.ArrayList(u32),
                        alloc: std.mem.Allocator,
                    };
                    var ctx: CollectCtx = .{ .list = &children, .alloc = allocator };
                    try program.plans.items[pid].forEachRowExpr(&ctx, struct {
                        fn visit(c: *CollectCtx, expr: RowExpr) !void {
                            try c.list.append(c.alloc, expr.func_index);
                        }
                    }.visit);
                }
            }
        }
    }

    for (children.items) |child| {
        try lowerFunctionBottomUp(program, child, initial_funcs, state, types, allocator);
    }
    try lowerFunctionPlans(program, fi, types, allocator);
    state[fi] = 2;
}

/// Rewrites `fi` in one pass, expanding every `.exec_plan` op into physical `col_*` ops.
fn lowerFunctionPlans(
    program: *ssa.Program,
    fi: u32,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
) !void {
    const has_plan = blk: {
        for (program.functions.items[fi].codes.items) |op| {
            if (op.tag == .exec_plan) break :blk true;
        }
        break :blk false;
    };
    if (!has_plan) return;

    var rw = try ssa.Rewriter.init(program, fi);
    defer rw.deinit();

    const old_len = rw.src().codes.items.len;
    for (0..old_len) |i| {
        _ = try rw.advanceBlocks(i);
        const op = rw.src().codes.items[i];
        const origin = rw.src().origins.items[i];
        if (op.tag != .exec_plan) {
            _ = try rw.copyOp(i);
            continue;
        }

        const pid = op.planId();
        const raw_inputs = op.extra(rw.src());
        const mapped_inputs = try allocator.alloc(ssa.ValueId, raw_inputs.len);
        defer allocator.free(mapped_inputs);
        for (raw_inputs, 0..) |v, idx| mapped_inputs[idx] = rw.remap[v];

        var lw: Lowerer = .{
            .program = program,
            .plan = &program.plans.items[pid],
            .inputs = mapped_inputs,
            .out = &rw.out,
            .tt = types,
            .origin = origin,
            .fallback_origin = origin,
        };
        rw.remap[i] = try lw.lowerPlan();
    }
    try rw.finishBlocks();
    rw.commit();
}

/// Per-column auxiliary lanes carried alongside column values through every relational operator.
const ColumnMeta = struct {
    /// Source column lineage key (`no_column_lineage` for computed columns, `no_value` when pruned).
    key: ssa.ValueId = ssa.no_value,
    /// Presentation program (`const_val 0` for plain, `no_value` when pruned).
    presentation: ssa.ValueId = ssa.no_value,
};

/// Columnar relation flowing between plan nodes during lowering.
///
/// `cols` is indexed by canonical column slot of `row_ty`; columns pruned by `plan_opt` hold
/// `ssa.no_value` so canonical slot numbers never shift. `mask` is a deferred filter mask applied
/// lazily before operators that require concrete rows.
const Bundle = struct {
    cols: std.ArrayList(ssa.ValueId) = .empty,
    meta: std.MultiArrayList(ColumnMeta) = .empty,
    row_keys: ?ssa.ValueId = null,
    lineage_source: ?ssa.ValueId = null,
    row_ty: type_table.TypeId,
    mask: ?ssa.ValueId = null,
    dynamic_source: ?ssa.ValueId = null,
    is_list: bool = false,
    elem_ty: type_table.TypeId = ssa.opaque_object,
    open_row: bool = false,

    fn deinit(self: *Bundle, allocator: std.mem.Allocator) void {
        self.cols.deinit(allocator);
        self.meta.deinit(allocator);
    }

    /// Returns any live data column holding the current row count (never `row_keys`, which may
    /// be 0 on unkeyed tables).
    fn anchorCol(self: *const Bundle) ?ssa.ValueId {
        for (self.cols.items) |col| {
            if (col != ssa.no_value) return col;
        }
        return null;
    }
};

const Lowerer = struct {
    program: *ssa.Program,
    plan: *const Plan,
    inputs: []const ssa.ValueId,
    out: *ssa.Function,
    tt: *const type_table.Table,
    origin: Atom,
    fallback_origin: Atom,

    fn nodeOrigin(self: *const Lowerer, node_id: NodeId) Atom {
        const orig = self.plan.origins.items[node_id];
        return if (orig == Atom.root) self.fallback_origin else orig;
    }

    fn append(self: *Lowerer, op: ssa.Op, ty: type_table.TypeId) !ssa.ValueId {
        return self.out.addOp(self.program.allocator, op, self.origin, ty);
    }

    fn addExtra(self: *Lowerer, items: []const u32) !u32 {
        return self.out.addExtra(self.program.allocator, items);
    }

    fn callIntrinsic(self: *Lowerer, comptime name: []const u8, args: []const ssa.ValueId, ty: type_table.TypeId) !ssa.ValueId {
        return emitIntrinsic(self.program.allocator, self.out, self.origin, name, args, ty);
    }

    fn lowerPlan(self: *Lowerer) !ssa.ValueId {
        const root = self.plan.root;
        switch (self.plan.nodes.items[root]) {
            .aggregate => |agg| {
                var b = try self.lowerRelation(agg.input);
                defer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(root);
                return self.aggregate(&b, agg);
            },
            else => {
                var b = try self.lowerRelation(root);
                defer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(root);
                return self.finalize(&b);
            },
        }
    }

    fn lowerRelation(self: *Lowerer, node_id: NodeId) !Bundle {
        const node = self.plan.nodes.items[node_id];
        switch (node) {
            .scan => |s| {
                self.origin = self.nodeOrigin(node_id);
                return self.scan(s);
            },
            .filter => |f| {
                var b = try self.lowerRelation(f.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.filter(&b, f.predicate);
                return b;
            },
            .map => |m| {
                var b = try self.lowerRelation(m.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.map(&b, m.func, m.result_ty);
                return b;
            },
            .project => |pr| {
                var b = try self.lowerRelation(pr.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.projectFields(&b, pr.cols, pr.result_ty);
                return b;
            },
            .project_row => |pr| {
                var b = try self.lowerRelation(pr.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.projectWholeRow(&b, pr.func, pr.result_ty);
                return b;
            },
            .sort => |s| {
                var b = try self.lowerRelation(s.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.sort(&b, s.keys, s.needed_cols);
                return b;
            },
            .group => |g| {
                var b = try self.lowerRelation(g.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.group(&b, g.fields, g.row_ty);
                return b;
            },
            .running => |r| {
                var b = try self.lowerRelation(r.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.running(&b, r.fields, r.keys, r.row_ty);
                return b;
            },
            .distinct => |d| {
                var b = try self.lowerRelation(d.input);
                errdefer b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                try self.distinct(&b);
                return b;
            },
            .join => |j| {
                var left_b = try self.lowerRelation(j.left);
                defer left_b.deinit(self.program.allocator);
                var right_b = try self.lowerRelation(j.right);
                defer right_b.deinit(self.program.allocator);
                self.origin = self.nodeOrigin(node_id);
                return self.join(&left_b, &right_b, j);
            },
            .aggregate => unreachable, // aggregate yields a scalar and can only be the plan root
        }
    }

    fn scan(self: *Lowerer, s: anytype) !Bundle {
        const a = self.program.allocator;
        const table_val = self.inputs[s.input];
        const table_ty = self.tt.unfolded(s.table_ty);
        const is_list = self.tt.get(table_ty) == .list;
        const row_ty = if (is_list) table_ty else self.tt.unfolded(self.tt.get(table_ty).table);
        const elem_ty: type_table.TypeId = if (is_list)
            self.tt.unfolded(self.tt.get(table_ty).list)
        else
            ssa.opaque_object;
        const dynamic_row = !is_list and switch (self.tt.get(row_ty)) {
            .record => |rec| rec.tail == .dynamic or rec.tail == .data,
            else => false,
        };
        const open_row = !is_list and !dynamic_row and switch (self.tt.get(row_ty)) {
            .record => |rec| rec.tail != .none,
            else => false,
        };
        var b: Bundle = .{
            .row_ty = row_ty,
            .dynamic_source = if (dynamic_row or open_row) table_val else null,
            .is_list = is_list,
            .elem_ty = elem_ty,
            .open_row = open_row,
        };
        errdefer b.deinit(a);

        if (is_list) {
            try b.cols.append(a, table_val);
        } else {
            b.row_keys = try self.callIntrinsic("__table_row_keys", &.{table_val}, ssa.opaque_object);
            b.lineage_source = table_val;
            if (!open_row) {
                const n = self.tt.get(row_ty).record.fields.len;
                const need_anchor_zero = (s.needed_cols != null and s.needed_cols.? == 0);
                var p: u32 = 0;
                while (p < n) : (p += 1) {
                    if (plan_mod.maskHasCol(s.needed_cols, p) or (need_anchor_zero and p == 0)) {
                        try b.cols.append(a, try self.append(.{ .tag = .get_field, .a = table_val, .data = p }, ssa.opaque_object));
                        try b.meta.append(a, try self.tableColumnMeta(table_val, p));
                    } else {
                        try b.cols.append(a, ssa.no_value);
                        try b.meta.append(a, .{});
                    }
                }
            }
        }
        return b;
    }

    fn emitClosure(self: *Lowerer, expr: RowExpr, func_override: ?u32) !ssa.ValueId {
        const a = self.program.allocator;
        const cap_slots = expr.captures.slice(self.plan.captures.items);
        var caps = try std.ArrayList(ssa.ValueId).initCapacity(a, cap_slots.len);
        defer caps.deinit(a);
        for (cap_slots) |slot| caps.appendAssumeCapacity(self.inputs[slot]);
        const caps_extra = try self.addExtra(caps.items);
        return self.append(.{
            .tag = .closure,
            .b = caps_extra,
            .c = @intCast(caps.items.len),
            .data = func_override orelse expr.func_index,
        }, ssa.opaque_object);
    }

    fn tableColumnMeta(self: *Lowerer, table: ssa.ValueId, p: u32) !ColumnMeta {
        return .{
            .key = try self.append(ssa.Op.tableColumnMeta(table, .key, p), .int),
            .presentation = try self.append(ssa.Op.tableColumnMeta(table, .presentation, p), ssa.opaque_object),
        };
    }

    fn setMeta(self: *Lowerer, b: *Bundle, metas: []const ColumnMeta) !void {
        b.meta.clearRetainingCapacity();
        for (metas) |meta| try b.meta.append(self.program.allocator, meta);
    }

    /// Materializes a closed bundle into a `Table` value (only used when `$row` escapes into
    /// `table_apply` or `project_row`, both of which prevent column pruning).
    fn snapshotTable(self: *Lowerer, b: *const Bundle, cols: []const ssa.ValueId) !ssa.ValueId {
        for (cols) |c| std.debug.assert(c != ssa.no_value);
        return emitMakeTableCols(
            self.program.allocator,
            self.out,
            self.origin,
            self.tt.unfolded(b.row_ty),
            b.row_keys orelse try self.append(.{ .tag = .const_val, .data = 0 }, .int),
            b.lineage_source orelse try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object),
            b.meta.items(.key),
            b.meta.items(.presentation),
            cols,
        );
    }

    /// Evaluates a row expression with optional dep columns, falling back to `wholeRowApplyWithDeps`
    /// only when `$row` escapes as a whole record.
    fn projectionLaneColumn(
        self: *Lowerer,
        b: *const Bundle,
        expr: RowExpr,
        dep_cols: []const ssa.ValueId,
        dt: obj_mod.DataType,
        lane: ?ssa.ValueId,
    ) !ssa.ValueId {
        if (try self.tryBuildRowApply(expr, b.cols.items, dep_cols, dt, lane, b.is_list, b.elem_ty, b.anchorCol(), null)) |col| {
            return col;
        }
        const target_fn = if (lane) |l| try laneFunction(self.program, expr.func_index, l) else expr.func_index;
        return self.wholeRowApplyWithDeps(b, b.cols.items, dep_cols, .{ .func_index = target_fn, .captures = expr.captures }, dt);
    }

    /// Lowers a single-result row expression (predicate / sort or group key / reducer operand):
    /// plain pick -> direct column; pure scalar -> `col_constant`; computed -> `col_apply`;
    /// escaping `$row` -> `table_apply`.
    fn rowExpr(
        self: *Lowerer,
        b: *const Bundle,
        expr: RowExpr,
        cols: []const ssa.ValueId,
        fallback_dt: ?obj_mod.DataType,
    ) !ssa.ValueId {
        if (try self.tryLowerRowExpr(expr, cols, fallback_dt, b.is_list, b.elem_ty, b.anchorCol(), null)) |col| {
            return col;
        }
        const dt = fallback_dt orelse closureResultDt(self.program, self.tt, expr.func_index).?;
        return self.wholeRowApply(b, cols, expr, dt);
    }

    fn wholeRowApplyWithDeps(
        self: *Lowerer,
        b: *const Bundle,
        cols: []const ssa.ValueId,
        dep_cols: []const ssa.ValueId,
        expr: RowExpr,
        dt: obj_mod.DataType,
    ) !ssa.ValueId {
        if (dep_cols.len == 0) return self.wholeRowApply(b, cols, expr, dt);
        const a = self.program.allocator;
        const table = if (b.dynamic_source) |src| src else try self.snapshotTable(b, cols);
        var id_fn: ssa.Function = .{ .owner = .lambda, .effects = .pure };
        errdefer id_fn.deinit(a);
        _ = try id_fn.startBlock(a);
        const arg0 = try id_fn.addArg(a, ssa.opaque_object);
        _ = try id_fn.addOp(a, .{ .tag = .ret, .a = arg0 }, .root, .void);
        try self.program.functions.append(a, id_fn);
        const id_fn_idx: u32 = @intCast(self.program.functions.items.len - 1);
        const id_closure = try self.append(.{ .tag = .closure, .data = id_fn_idx }, ssa.opaque_object);
        const rows_col = try self.append(.{
            .tag = .table_apply,
            .a = table,
            .b = id_closure,
            .data = ssa.Op.applyData(.record, false),
        }, ssa.opaque_object);

        var inputs = try std.ArrayList(ssa.ValueId).initCapacity(a, 1 + dep_cols.len);
        defer inputs.deinit(a);
        inputs.appendAssumeCapacity(rows_col);
        inputs.appendSliceAssumeCapacity(dep_cols);
        const in_extra = try self.addExtra(inputs.items);
        const closure_val = try self.emitClosure(expr, null);
        const child_fn = &self.program.functions.items[expr.func_index];
        const has_effects = child_fn.effects.hasSideEffectsOrTraps() or hasDceRootOp(child_fn);
        return self.append(.{
            .tag = .col_apply,
            .a = closure_val,
            .b = in_extra,
            .c = @intCast(inputs.items.len),
            .data = ssa.Op.applyDataWithEffects(dt, closureReturnsOption(self.program, self.tt, expr.func_index), has_effects),
        }, ssa.opaque_object);
    }

    fn wholeRowApply(self: *Lowerer, b: *const Bundle, cols: []const ssa.ValueId, expr: RowExpr, dt: obj_mod.DataType) !ssa.ValueId {
        const child_fn = &self.program.functions.items[expr.func_index];
        const has_effects = child_fn.effects.hasSideEffectsOrTraps() or hasDceRootOp(child_fn);
        const apply_data = ssa.Op.applyDataWithEffects(dt, closureReturnsOption(self.program, self.tt, expr.func_index), has_effects);
        if (b.is_list) {
            const closure_val = try self.emitClosure(expr, null);
            const in_extra = try self.addExtra(&.{cols[0]});
            return self.append(.{ .tag = .col_apply, .a = closure_val, .b = in_extra, .c = 1, .data = apply_data }, ssa.opaque_object);
        }
        const table = if (b.dynamic_source) |src| src else try self.snapshotTable(b, cols);
        const closure_val = try self.emitClosure(expr, null);
        return self.append(.{ .tag = .table_apply, .a = table, .b = closure_val, .data = apply_data }, ssa.opaque_object);
    }

    fn forceMask(self: *Lowerer, b: *Bundle) !void {
        const m = b.mask orelse return;
        if (b.dynamic_source) |src| {
            b.dynamic_source = try self.callIntrinsic("__table_compact", &.{ src, m }, ssa.opaque_object);
            b.mask = null;
            try self.reloadDynamicColumns(b);
            return;
        }
        for (b.cols.items) |*col| {
            if (col.* == ssa.no_value) continue;
            col.* = try self.append(.{ .tag = .col_compact, .a = col.*, .b = m }, ssa.opaque_object);
        }
        if (b.row_keys) |row_keys| {
            b.row_keys = try self.append(.{ .tag = .col_compact, .a = row_keys, .b = m }, ssa.opaque_object);
        }
        b.mask = null;
    }

    fn reloadDynamicColumns(self: *Lowerer, b: *Bundle) !void {
        const src = b.dynamic_source orelse return;
        b.cols.clearRetainingCapacity();
        b.meta.clearRetainingCapacity();
        b.row_keys = try self.callIntrinsic("__table_row_keys", &.{src}, ssa.opaque_object);
        b.lineage_source = src;
        if (b.open_row) return;
        const n = self.tt.get(self.tt.unfolded(b.row_ty)).record.fields.len;
        var p: u32 = 0;
        while (p < n) : (p += 1) {
            try b.cols.append(self.program.allocator, try self.append(.{ .tag = .get_field, .a = src, .data = p }, ssa.opaque_object));
            try b.meta.append(self.program.allocator, try self.tableColumnMeta(src, p));
        }
    }

    fn filter(self: *Lowerer, b: *Bundle, predicate: RowExpr) !void {
        if (b.mask) |prev_mask| {
            if (b.dynamic_source == null and !b.open_row) {
                if (try self.tryLowerRowExpr(predicate, b.cols.items, .boolean, b.is_list, b.elem_ty, b.anchorCol(), prev_mask)) |combined| {
                    b.mask = combined;
                    return;
                }
            }
            try self.forceMask(b);
        }
        b.mask = try self.rowExpr(b, predicate, b.cols.items, .boolean);
    }

    fn sort(self: *Lowerer, b: *Bundle, keys_range: plan_mod.Range(plan_mod.SortKey), needed_cols: ?plan_mod.ColMask) !void {
        try self.forceMask(b);
        const a = self.program.allocator;
        const sort_keys = keys_range.slice(self.plan.sort_keys.items);
        var keys = try std.ArrayList(ssa.ValueId).initCapacity(a, sort_keys.len);
        defer keys.deinit(a);
        var descending: u64 = 0;
        for (sort_keys, 0..) |sk, i| {
            if (sk.descending) descending |= @as(u64, 1) << @intCast(i);
            keys.appendAssumeCapacity(try self.rowExpr(b, sk.expr, b.cols.items, sk.dt));
        }
        const keys_extra = try self.addExtra(keys.items);
        const perm = try self.append(.{ .tag = .col_order, .b = keys_extra, .c = @intCast(keys.items.len), .data = descending }, ssa.opaque_object);
        if (b.dynamic_source) |src| {
            b.dynamic_source = try self.callIntrinsic("__table_gather", &.{ src, perm }, ssa.opaque_object);
            try self.reloadDynamicColumns(b);
            return;
        }
        const need_anchor = (!b.is_list and needed_cols != null and needed_cols.? == 0);
        var kept_anchor = false;
        for (b.cols.items, 0..) |*col, p| {
            if (col.* == ssa.no_value) continue;
            if (!b.is_list and !plan_mod.maskHasCol(needed_cols, p)) {
                if (need_anchor and !kept_anchor) {
                    col.* = try self.append(.{ .tag = .col_gather, .a = col.*, .b = perm }, ssa.opaque_object);
                    kept_anchor = true;
                } else {
                    col.* = ssa.no_value;
                }
                continue;
            }
            col.* = try self.append(.{ .tag = .col_gather, .a = col.*, .b = perm }, ssa.opaque_object);
        }
        if (b.row_keys) |row_keys| {
            b.row_keys = try self.append(.{ .tag = .col_gather, .a = row_keys, .b = perm }, ssa.opaque_object);
        }
    }

    fn distinct(self: *Lowerer, b: *Bundle) !void {
        try self.forceMask(b);
        if (b.dynamic_source) |src| {
            b.dynamic_source = try self.callIntrinsic("__table_distinct", &.{src}, ssa.opaque_object);
            try self.reloadDynamicColumns(b);
            return;
        }
        const a = self.program.allocator;
        const original = try a.dupe(ssa.ValueId, b.cols.items);
        defer a.free(original);
        const keys_extra = try self.addExtra(b.cols.items);
        const perm = try self.append(.{ .tag = .col_order, .b = keys_extra, .c = @intCast(b.cols.items.len), .data = 0 }, ssa.opaque_object);
        for (b.cols.items) |*col| col.* = try self.append(.{ .tag = .col_gather, .a = col.*, .b = perm }, ssa.opaque_object);
        const seg_extra = try self.addExtra(b.cols.items);
        const starts = try self.append(.{ .tag = .col_segment, .b = seg_extra, .c = @intCast(b.cols.items.len) }, ssa.opaque_object);
        const winners = try self.append(.{ .tag = .col_gather, .a = perm, .b = starts }, ssa.opaque_object);
        const winners_extra = try self.addExtra(&.{winners});
        const winners_perm = try self.append(.{ .tag = .col_order, .b = winners_extra, .c = 1, .data = 0 }, ssa.opaque_object);
        const winners_sorted = try self.append(.{ .tag = .col_gather, .a = winners, .b = winners_perm }, ssa.opaque_object);
        for (b.cols.items, original) |*col, source| {
            col.* = try self.append(.{ .tag = .col_gather, .a = source, .b = winners_sorted }, ssa.opaque_object);
        }
        if (b.row_keys) |row_keys| {
            b.row_keys = try self.append(.{ .tag = .col_gather, .a = row_keys, .b = winners_sorted }, ssa.opaque_object);
        }
    }

    fn projectWholeRow(self: *Lowerer, b: *Bundle, func: RowExpr, result_ty: type_table.TypeId) !void {
        const out_row = self.tt.tableRow(result_ty).?;
        const fields = self.tt.recordType(out_row).?.fields;
        try self.forceMask(b);
        const src = if (b.dynamic_source) |ds| ds else try self.snapshotTable(b, b.cols.items);
        const closure_val = try self.emitClosure(func, null);
        const proj_fn = &self.program.functions.items[func.func_index];
        const proj_effects = proj_fn.effects.hasSideEffectsOrTraps() or hasDceRootOp(proj_fn);
        const rows_col = try self.append(.{
            .tag = .table_apply,
            .a = src,
            .b = closure_val,
            .data = ssa.Op.applyDataWithEffects(.record, false, proj_effects),
        }, ssa.opaque_object);
        const table = try self.append(.{
            .tag = .table_from_records,
            .a = rows_col,
            .b = b.row_keys orelse try self.append(.{ .tag = .const_val, .data = 0 }, .int),
            .data = @backingInt(out_row),
        }, ssa.opaque_object);

        const a = self.program.allocator;
        var projected: std.ArrayList(ColumnMeta) = .empty;
        defer projected.deinit(a);
        const no_key = try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int);
        const default_presentation = try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object);
        for (0..fields.len) |_| {
            try projected.append(a, .{
                .key = no_key,
                .presentation = default_presentation,
            });
        }
        b.cols.clearRetainingCapacity();
        var p: u32 = 0;
        while (p < fields.len) : (p += 1) {
            try b.cols.append(a, try self.append(.{ .tag = .get_field, .a = table, .data = p }, ssa.opaque_object));
        }
        try self.setMeta(b, projected.items);
        b.row_keys = try self.callIntrinsic("__table_row_keys", &.{table}, ssa.opaque_object);
        b.mask = null;
        b.row_ty = out_row;
        b.is_list = false;
        b.elem_ty = ssa.opaque_object;
        b.dynamic_source = null;
        b.open_row = false;
    }

    fn projectFields(self: *Lowerer, b: *Bundle, cols_range: plan_mod.Range(plan_mod.ProjectCol), result_ty: type_table.TypeId) !void {
        const a = self.program.allocator;
        const out_row_ty = self.tt.tableRow(result_ty).?;
        const out_rec = self.tt.recordType(out_row_ty).?;
        const proj_cols = cols_range.slice(self.plan.project_cols.items);
        const col_count = proj_cols.len;

        try self.forceMask(b);
        const anchor = b.anchorCol();

        const out_cols = try a.alloc(ssa.ValueId, col_count);
        defer a.free(out_cols);
        const out_meta = try a.alloc(ColumnMeta, col_count);
        defer a.free(out_meta);
        const built_eval = try a.alloc(ssa.ValueId, col_count);
        defer a.free(built_eval);
        const built_pres = try a.alloc(ssa.ValueId, col_count);
        defer a.free(built_pres);
        var dep_cols_buf: std.ArrayList(ssa.ValueId) = .empty;
        defer dep_cols_buf.deinit(a);

        const default_presentation = try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object);

        for (proj_cols, 0..) |c, eval_idx| {
            dep_cols_buf.clearRetainingCapacity();
            const deps = c.deps.slice(self.plan.deps.items);
            for (deps) |dep_idx| try dep_cols_buf.append(a, built_eval[dep_idx]);
            const dep_cols = dep_cols_buf.items;

            var picked: ?u32 = null;
            var coalesced_pres: ?ssa.ValueId = null;

            const col = switch (c.value) {
                .pick => |slot| blk: {
                    picked = slot;
                    break :blk b.cols.items[slot];
                },
                .expr => |expr| blk: {
                    const slot_ty = out_rec.slotField(c.out_slot).ty;
                    const fdt = type_abi.dataTypeFor(self.tt, slot_ty).?;
                    const nullable = self.tt.typeIsNullable(slot_ty);

                    const child_fn = &self.program.functions.items[expr.func_index];
                    if (child_fn.singleRet()) |logical| {
                        const no_side_effects = !hasDceRootOp(child_fn);
                        if (no_side_effects and !b.open_row) {
                            if (pickColumn(self.program, expr.func_index, logical)) |ci| {
                                if (ci < b.cols.items.len and b.cols.items[ci] != ssa.no_value) {
                                    break :blk b.cols.items[ci];
                                }
                            }
                        }
                        if (no_side_effects and logical >= 1 and logical <= dep_cols.len) {
                            break :blk dep_cols[logical - 1];
                        }
                        if (!nullable) {
                            if (try self.buildProjectionCoalesce(expr, b.cols.items, dep_cols, fdt, logical)) |coalesced| {
                                if (coalesced.source_col) |ci| {
                                    coalesced_pres = try self.append(.{ .tag = .without_seat, .a = b.meta.items(.presentation)[ci] }, ssa.opaque_object);
                                } else if (coalesced.source_dep) |di| {
                                    coalesced_pres = try self.append(.{ .tag = .without_seat, .a = built_pres[deps[di]] }, ssa.opaque_object);
                                }
                                break :blk coalesced.col;
                            }
                        }
                        if (no_side_effects) {
                            if (anchor) |anc| {
                                if (try self.scalarFallbackValue(expr, dep_cols.len, logical)) |scalar| {
                                    break :blk try self.append(.{
                                        .tag = .col_constant,
                                        .a = anc,
                                        .b = scalar,
                                        .data = ssa.Op.applyData(fdt, nullable),
                                    }, ssa.opaque_object);
                                }
                            }
                        }
                        break :blk try self.projectionLaneColumn(b, expr, dep_cols, fdt, logical);
                    }
                    break :blk try self.projectionLaneColumn(b, expr, dep_cols, fdt, null);
                },
            };
            built_eval[eval_idx] = col;
            out_cols[c.out_slot] = col;

            const key = if (picked) |ci|
                b.meta.items(.key)[ci]
            else
                try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int);

            var presentation = if (picked) |ci| b.meta.items(.presentation)[ci] else coalesced_pres orelse default_presentation;
            if (c.presentation != plan_mod.no_input) {
                presentation = try self.append(.{
                    .tag = .merge_presentation,
                    .a = presentation,
                    .b = self.inputs[c.presentation],
                }, ssa.opaque_object);
            }
            built_pres[eval_idx] = presentation;

            out_meta[c.out_slot] = .{
                .key = key,
                .presentation = presentation,
            };
        }

        b.cols.clearRetainingCapacity();
        try b.cols.appendSlice(a, out_cols);
        try self.setMeta(b, out_meta);
        b.row_ty = out_row_ty;
        b.dynamic_source = null;
        b.open_row = false;
    }

    fn aggregate(self: *Lowerer, b: *Bundle, agg: anytype) !ssa.ValueId {
        const count_mode = obj_mod.CountMode.forOperand(agg.reducer, agg.value != null, agg.dt);
        if (count_mode == .rows and agg.reducer == .count) {
            if (b.mask) |m| {
                const bits = (ssa.ReduceMeta{ .reducer = .count, .dt = .boolean, .count = .true_only }).bits();
                return self.append(.{ .tag = .col_reduce, .a = m, .data = bits }, agg.result_ty);
            }
            if (b.anchorCol()) |anchor| {
                const bits = (ssa.ReduceMeta{ .reducer = .count, .dt = agg.dt, .count = .rows }).bits();
                return self.append(.{ .tag = .col_reduce, .a = anchor, .data = bits }, agg.result_ty);
            }
            const src = b.dynamic_source orelse b.lineage_source.?;
            return self.append(.{ .tag = .len, .a = src }, agg.result_ty);
        }
        const val_expr = agg.value.?;
        if (b.mask) |m| {
            if (b.dynamic_source == null and !b.open_row) {
                const child_fn = &self.program.functions.items[val_expr.func_index];
                if (!hasDceRootOp(child_fn)) {
                    if (child_fn.singleBlockRet()) |ret_val| {
                        if (b.is_list and ret_val == 0) {
                            const compacted = try self.append(.{ .tag = .col_compact, .a = b.cols.items[0], .b = m }, ssa.opaque_object);
                            const bits = (ssa.ReduceMeta{ .reducer = agg.reducer, .dt = agg.dt, .count = count_mode }).bits();
                            return self.append(.{ .tag = .col_reduce, .a = compacted, .data = bits }, agg.result_ty);
                        } else if (!b.is_list) {
                            if (pickColumn(self.program, val_expr.func_index, ret_val)) |idx| {
                                if (idx < b.cols.items.len and b.cols.items[idx] != ssa.no_value) {
                                    const compacted = try self.append(.{ .tag = .col_compact, .a = b.cols.items[idx], .b = m }, ssa.opaque_object);
                                    const bits = (ssa.ReduceMeta{ .reducer = agg.reducer, .dt = agg.dt, .count = count_mode }).bits();
                                    return self.append(.{ .tag = .col_reduce, .a = compacted, .data = bits }, agg.result_ty);
                                }
                            }
                        }
                    }
                }
                if (try self.tryLowerRowExpr(val_expr, b.cols.items, agg.dt, b.is_list, b.elem_ty, b.anchorCol(), m)) |masked_col| {
                    const compacted = try self.append(.{ .tag = .col_compact, .a = masked_col, .b = m }, ssa.opaque_object);
                    const bits = (ssa.ReduceMeta{ .reducer = agg.reducer, .dt = agg.dt, .count = count_mode }).bits();
                    return self.append(.{ .tag = .col_reduce, .a = compacted, .data = bits }, agg.result_ty);
                }
            }
        }
        try self.forceMask(b);
        const value_col = try self.rowExpr(b, val_expr, b.cols.items, agg.dt);
        const bits = (ssa.ReduceMeta{ .reducer = agg.reducer, .dt = agg.dt, .count = count_mode }).bits();
        return self.append(.{ .tag = .col_reduce, .a = value_col, .data = bits }, agg.result_ty);
    }

    fn map(self: *Lowerer, b: *Bundle, func: RowExpr, result_ty: type_table.TypeId) !void {
        const list_ty = self.tt.get(self.tt.unfolded(result_ty));
        const dt = type_abi.dataTypeFor(self.tt, list_ty.list).?;
        try self.forceMask(b);
        const col = try self.rowExpr(b, func, b.cols.items, dt);
        b.cols.clearRetainingCapacity();
        try b.cols.append(self.program.allocator, col);
        b.meta.clearRetainingCapacity();
        b.row_keys = null;
        b.lineage_source = null;
        b.is_list = true;
        b.elem_ty = self.tt.unfolded(list_ty.list);
        b.dynamic_source = null;
        b.open_row = false;
    }

    fn group(self: *Lowerer, b: *Bundle, fields_range: plan_mod.Range(plan_mod.GroupField), row_ty: type_table.TypeId) !void {
        try self.forceMask(b);
        const a = self.program.allocator;
        const g_fields = fields_range.slice(self.plan.group_fields.items);
        const field_count = g_fields.len;
        const out_row = self.tt.unfolded(row_ty);
        const out_rec = self.tt.structural(out_row).record;
        const written_fields = out_rec.fields;

        var key_cols: std.ArrayList(ssa.ValueId) = .empty;
        defer key_cols.deinit(a);
        const field_key_slot = try a.alloc(?usize, field_count);
        defer a.free(field_key_slot);
        for (g_fields, 0..) |field, f| {
            switch (field) {
                .key => |expr| {
                    field_key_slot[f] = key_cols.items.len;
                    try key_cols.append(a, try self.rowExpr(b, expr, b.cols.items, type_abi.dataTypeFor(self.tt, written_fields[f].ty)));
                },
                .aggregate, .nest => field_key_slot[f] = null,
            }
        }

        const keys_extra = try self.addExtra(key_cols.items);
        const perm = try self.append(.{ .tag = .col_order, .b = keys_extra, .c = @intCast(key_cols.items.len), .data = 0 }, ssa.opaque_object);
        const sorted_cols = try a.dupe(ssa.ValueId, b.cols.items);
        defer a.free(sorted_cols);
        for (sorted_cols) |*c| {
            if (c.* == ssa.no_value) continue;
            c.* = try self.append(.{ .tag = .col_gather, .a = c.*, .b = perm }, ssa.opaque_object);
        }
        for (key_cols.items) |*kc| kc.* = try self.append(.{ .tag = .col_gather, .a = kc.*, .b = perm }, ssa.opaque_object);
        if (b.dynamic_source) |src| {
            b.dynamic_source = try self.callIntrinsic("__table_gather", &.{ src, perm }, ssa.opaque_object);
        }

        const seg_extra = try self.addExtra(key_cols.items);
        const starts = try self.append(.{ .tag = .col_segment, .b = seg_extra, .c = @intCast(key_cols.items.len) }, ssa.opaque_object);

        const out_written = try a.alloc(ssa.ValueId, field_count);
        defer a.free(out_written);
        const out_presentations = try a.alloc(?ssa.ValueId, field_count);
        defer a.free(out_presentations);
        @memset(out_presentations, null);
        for (g_fields, 0..) |field, f| {
            switch (field) {
                .key => |expr| {
                    const slot = field_key_slot[f].?;
                    out_written[f] = try self.append(.{ .tag = .col_gather, .a = key_cols.items[slot], .b = starts }, ssa.opaque_object);
                    if (pickedColumnProgram(self.program, expr.func_index, b)) |prog| {
                        out_presentations[f] = try self.append(.{ .tag = .without_seat, .a = prog }, ssa.opaque_object);
                    }
                },
                .nest => {
                    const input_fields = self.tt.get(self.tt.unfolded(b.row_ty)).record.fields;
                    out_written[f] = try lowerNest(a, self.out, written_fields[f].ty, input_fields, sorted_cols, b.meta.items(.presentation), starts, self.tt, self.origin);
                },
                .aggregate => |ag| {
                    const count_mode = obj_mod.CountMode.forOperand(ag.reducer, ag.value != null, ag.dt);
                    const value_col = if (count_mode == .rows and ag.reducer == .count) blk: {
                        for (sorted_cols) |sc| {
                            if (sc != ssa.no_value) break :blk sc;
                        }
                        break :blk key_cols.items[0];
                    } else try self.rowExpr(b, ag.value.?, sorted_cols, ag.dt);
                    const bits = (ssa.ReduceMeta{ .reducer = ag.reducer, .dt = ag.dt, .count = count_mode }).bits();
                    out_written[f] = try self.append(.{ .tag = .col_reduce_seg, .a = value_col, .b = starts, .data = bits }, ssa.opaque_object);
                    if (reducerKeepsFormat(ag.reducer)) {
                        if (ag.value) |expr| {
                            if (pickedColumnProgram(self.program, expr.func_index, b)) |prog| {
                                out_presentations[f] = try self.append(.{ .tag = .without_seat, .a = prog }, ssa.opaque_object);
                            }
                        }
                    }
                },
            }
        }

        try b.cols.resize(a, field_count);
        for (0..field_count) |f| b.cols.items[out_rec.canonicalSlot(f)] = out_written[f];
        const plain: ColumnMeta = .{
            .key = try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int),
            .presentation = try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object),
        };
        b.meta.clearRetainingCapacity();
        try b.meta.resize(a, field_count);
        for (0..field_count) |f| b.meta.set(f, plain);
        for (0..field_count) |f| {
            if (out_presentations[f]) |prog| b.meta.items(.presentation)[out_rec.canonicalSlot(f)] = prog;
        }
        b.row_keys = null;
        b.lineage_source = null;
        b.row_ty = out_row;
        b.is_list = false;
        b.elem_ty = ssa.opaque_object;
        b.mask = null;
        b.dynamic_source = null;
        b.open_row = false;
    }

    fn running(
        self: *Lowerer,
        b: *Bundle,
        fields_range: plan_mod.Range(plan_mod.RunningField),
        keys_range: plan_mod.Range(plan_mod.KeyExpr),
        row_ty: type_table.TypeId,
    ) !void {
        try self.forceMask(b);
        const a = self.program.allocator;
        const r_fields = fields_range.slice(self.plan.running_fields.items);
        const r_keys = keys_range.slice(self.plan.key_exprs.items);
        const out_row = self.tt.unfolded(row_ty);
        const out_rec = self.tt.structural(out_row).record;
        const out_written = out_rec.fields;
        const in_rec = self.tt.recordType(b.row_ty).?;
        const in_written = in_rec.fields;
        const anchor = b.anchorCol().?;

        var key_cols: std.ArrayList(ssa.ValueId) = .empty;
        defer key_cols.deinit(a);
        for (r_keys) |k| {
            try key_cols.append(a, try self.rowExpr(b, k.expr, b.cols.items, k.dt));
        }
        if (key_cols.items.len == 0) {
            const zero = try self.append(.{ .tag = .const_val, .data = 0 }, .int);
            try key_cols.append(a, try self.append(.{ .tag = .col_constant, .a = anchor, .b = zero, .data = @backingInt(obj_mod.DataType.int64) }, ssa.opaque_object));
        }
        const keys_extra = try self.addExtra(key_cols.items);
        const perm = try self.append(.{ .tag = .col_order, .b = keys_extra, .c = @intCast(key_cols.items.len), .data = 0 }, ssa.opaque_object);
        const sorted_keys = try a.dupe(ssa.ValueId, key_cols.items);
        defer a.free(sorted_keys);
        for (sorted_keys) |*kc| kc.* = try self.append(.{ .tag = .col_gather, .a = kc.*, .b = perm }, ssa.opaque_object);
        const seg_extra = try self.addExtra(sorted_keys);
        const starts = try self.append(.{ .tag = .col_segment, .b = seg_extra, .c = @intCast(sorted_keys.len) }, ssa.opaque_object);
        const perm_extra = try self.addExtra(&.{perm});
        const inverse = try self.append(.{ .tag = .col_order, .b = perm_extra, .c = 1, .data = 0 }, ssa.opaque_object);

        const field_count = out_written.len;
        const out_cols = try a.alloc(ssa.ValueId, field_count);
        defer a.free(out_cols);
        const out_meta = try a.alloc(ColumnMeta, field_count);
        defer a.free(out_meta);
        const plain: ColumnMeta = .{
            .key = try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int),
            .presentation = try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object),
        };
        for (r_fields, 0..) |field, f| {
            const canonical = out_rec.canonicalSlot(f);
            switch (field) {
                .keep => {
                    const in_wi = type_table.Table.writtenIndexOfName(in_written, out_written[f].name).?;
                    const input = in_rec.canonicalSlot(in_wi);
                    out_cols[canonical] = b.cols.items[input];
                    out_meta[canonical] = b.meta.get(input);
                },
                .aggregate => |ag| {
                    const count_mode = obj_mod.CountMode.forOperand(ag.reducer, ag.value != null, ag.dt);
                    const value_col = if (count_mode == .rows and ag.reducer == .count)
                        anchor
                    else
                        try self.rowExpr(b, ag.value.?, b.cols.items, ag.dt);
                    const sorted = try self.append(.{ .tag = .col_gather, .a = value_col, .b = perm }, ssa.opaque_object);
                    const bits = (ssa.ReduceMeta{ .reducer = ag.reducer, .dt = ag.dt, .count = count_mode, .offset = ag.offset }).bits();
                    const scanned = try self.append(.{ .tag = .col_scan_seg, .a = sorted, .b = starts, .data = bits }, ssa.opaque_object);
                    out_cols[canonical] = try self.append(.{ .tag = .col_gather, .a = scanned, .b = inverse }, ssa.opaque_object);
                    out_meta[canonical] = plain;
                    if (reducerKeepsFormat(ag.reducer)) {
                        if (ag.value) |expr| {
                            if (pickedColumnProgram(self.program, expr.func_index, b)) |prog| {
                                out_meta[canonical].presentation = try self.append(.{ .tag = .without_seat, .a = prog }, ssa.opaque_object);
                            }
                        }
                    }
                },
            }
        }

        try b.cols.resize(a, field_count);
        @memcpy(b.cols.items, out_cols);
        try self.setMeta(b, out_meta);
        b.row_ty = out_row;
    }

    /// Lowers `embed` / `lookup` directly over two child `Bundle`s without materializing
    /// intermediate tables, respecting `j.needed_cols` to skip unused right gathers/takes.
    fn join(self: *Lowerer, left_b: *Bundle, right_b: *Bundle, j: anytype) !Bundle {
        try self.forceMask(left_b);
        try self.forceMask(right_b);

        const a = self.program.allocator;
        const keys = j.keys.slice(self.plan.join_keys.items);
        const left_rec = self.tt.structural(j.left_row).record;
        const right_rec = self.tt.structural(j.right_row).record;
        const result_row = self.tt.unfolded(j.result_row);
        const result_rec = self.tt.structural(result_row).record;
        const left_fields = left_rec.fields;
        const right_fields = right_rec.fields;
        const result_fields = result_rec.fields;
        const inner_written = if (j.lookup) result_fields.len else result_fields.len - 1;

        // Check whether any right-table column (or embed inner) is actually needed downstream.
        var needs_right_probe = false;
        for (result_fields, 0..) |rf, f| {
            const canonical = result_rec.canonicalSlot(f);
            if (!plan_mod.maskHasCol(j.needed_cols, canonical)) continue;
            if (f == inner_written or (j.lookup and type_table.Table.writtenIndexOfName(left_fields, rf.name) == null)) {
                needs_right_probe = true;
                break;
            }
        }

        var perm: ssa.ValueId = ssa.no_value;
        var inner: ssa.ValueId = ssa.no_value;
        var match: ssa.ValueId = ssa.no_value;
        if (needs_right_probe) {
            const right_key_cols = try a.alloc(ssa.ValueId, keys.len);
            defer a.free(right_key_cols);
            for (keys, 0..) |jk, ki| right_key_cols[ki] = right_b.cols.items[jk.right_col];
            const key_extra = try self.addExtra(right_key_cols);
            perm = try self.append(.{ .tag = .col_order, .b = key_extra, .c = @intCast(keys.len), .data = 0 }, ssa.opaque_object);

            const sorted_keys = try a.alloc(ssa.ValueId, keys.len);
            defer a.free(sorted_keys);
            for (right_key_cols, 0..) |rk, ki| {
                sorted_keys[ki] = try self.append(.{ .tag = .col_gather, .a = rk, .b = perm }, ssa.opaque_object);
            }

            if (j.lookup) {
                var match_extra: std.ArrayList(ssa.ValueId) = .empty;
                defer match_extra.deinit(a);
                try match_extra.appendSlice(a, sorted_keys);
                for (keys) |jk| try match_extra.append(a, left_b.cols.items[jk.left_col]);
                const match_start = try self.addExtra(match_extra.items);
                match = try self.append(.{ .tag = .col_match, .b = match_start, .c = @intCast(match_extra.items.len) }, ssa.opaque_object);
            } else {
                const sub_fields = self.tt.get(self.tt.unfolded(j.sub_row)).record.fields;
                const child_cols = try a.alloc(ssa.ValueId, sub_fields.len);
                defer a.free(child_cols);
                const child_programs = try a.alloc(ssa.ValueId, sub_fields.len);
                defer a.free(child_programs);
                for (sub_fields, 0..) |sf, wi| {
                    const t2_written = type_table.Table.writtenIndexOfName(right_fields, sf.name).?;
                    const t2_slot = right_rec.canonicalSlot(t2_written);
                    const sorted = try self.append(.{ .tag = .col_gather, .a = right_b.cols.items[t2_slot], .b = perm }, ssa.opaque_object);
                    const sub_slot = self.tt.canonicalIndex(sub_fields, wi);
                    child_cols[sub_slot] = sorted;
                    child_programs[sub_slot] = right_b.meta.items(.presentation)[t2_slot];
                }
                var join_extra: std.ArrayList(ssa.ValueId) = .empty;
                defer join_extra.deinit(a);
                try join_extra.appendSlice(a, child_cols);
                try join_extra.appendSlice(a, child_programs);
                try join_extra.appendSlice(a, sorted_keys);
                for (keys) |jk| try join_extra.append(a, left_b.cols.items[jk.left_col]);
                const join_start = try self.addExtra(join_extra.items);
                inner = try self.append(.{
                    .tag = .col_nest_join,
                    .a = @intCast(sub_fields.len),
                    .b = join_start,
                    .c = @intCast(join_extra.items.len),
                    .data = @backingInt(j.sub_row),
                }, ssa.opaque_object);
            }
        }

        var out_b: Bundle = .{
            .row_ty = result_row,
            .row_keys = left_b.row_keys,
            .lineage_source = left_b.lineage_source,
        };
        errdefer out_b.deinit(a);
        try out_b.cols.resize(a, result_fields.len);
        @memset(out_b.cols.items, ssa.no_value);
        try out_b.meta.resize(a, result_fields.len);
        for (0..result_fields.len) |ci| out_b.meta.set(ci, .{});

        var no_key_val: ?ssa.ValueId = null;
        var plain_pres_val: ?ssa.ValueId = null;
        const need_anchor = (j.needed_cols != null and j.needed_cols.? == 0);
        var placed_anchor = false;

        for (result_fields, 0..) |rf, f| {
            const canonical = result_rec.canonicalSlot(f);
            const is_needed = plan_mod.maskHasCol(j.needed_cols, canonical);
            if (!is_needed) {
                if (need_anchor and !placed_anchor and f != inner_written) {
                    if (type_table.Table.writtenIndexOfName(left_fields, rf.name)) |t1_written| {
                        const t1_slot = left_rec.canonicalSlot(t1_written);
                        if (left_b.cols.items[t1_slot] != ssa.no_value) {
                            out_b.cols.items[canonical] = left_b.cols.items[t1_slot];
                            out_b.meta.set(canonical, left_b.meta.get(t1_slot));
                            placed_anchor = true;
                        }
                    }
                }
                continue;
            }

            if (f == inner_written) {
                const nk = no_key_val orelse blk: {
                    no_key_val = try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int);
                    break :blk no_key_val.?;
                };
                const pp = plain_pres_val orelse blk: {
                    plain_pres_val = try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object);
                    break :blk plain_pres_val.?;
                };
                out_b.cols.items[canonical] = inner;
                out_b.meta.set(canonical, .{ .key = nk, .presentation = pp });
            } else if (j.lookup and type_table.Table.writtenIndexOfName(left_fields, rf.name) == null) {
                const t2_written = type_table.Table.writtenIndexOfName(right_fields, rf.name).?;
                const t2_slot = right_rec.canonicalSlot(t2_written);
                const sorted = try self.append(.{ .tag = .col_gather, .a = right_b.cols.items[t2_slot], .b = perm }, ssa.opaque_object);
                const taken = try self.append(.{ .tag = .col_take, .a = sorted, .b = match }, ssa.opaque_object);
                const nk = no_key_val orelse blk: {
                    no_key_val = try self.append(.{ .tag = .const_val, .data = obj_mod.no_column_lineage }, .int);
                    break :blk no_key_val.?;
                };
                out_b.cols.items[canonical] = taken;
                out_b.meta.set(canonical, .{
                    .key = nk,
                    .presentation = right_b.meta.items(.presentation)[t2_slot],
                });
            } else {
                const t1_written = type_table.Table.writtenIndexOfName(left_fields, rf.name).?;
                const t1_slot = left_rec.canonicalSlot(t1_written);
                out_b.cols.items[canonical] = left_b.cols.items[t1_slot];
                out_b.meta.set(canonical, left_b.meta.get(t1_slot));
            }
        }
        return out_b;
    }

    fn finalize(self: *Lowerer, b: *Bundle) !ssa.ValueId {
        try self.forceMask(b);
        if (b.is_list) return b.cols.items[0];
        if (b.dynamic_source) |src| return src;
        return emitMakeTableCols(
            self.program.allocator,
            self.out,
            self.origin,
            self.tt.unfolded(b.row_ty),
            b.row_keys orelse try self.append(.{ .tag = .const_val, .data = 0 }, .int),
            b.lineage_source orelse try self.append(.{ .tag = .const_val, .data = 0 }, ssa.opaque_object),
            b.meta.items(.key),
            b.meta.items(.presentation),
            b.cols.items,
        );
    }

    // Row expression columnar synthesis

    fn tryLowerRowExpr(
        self: *Lowerer,
        expr: RowExpr,
        cols: []const ssa.ValueId,
        fallback_dt: ?obj_mod.DataType,
        is_list: bool,
        elem_ty: type_table.TypeId,
        anchor: ?ssa.ValueId,
        active_mask: ?ssa.ValueId,
    ) !?ssa.ValueId {
        const child = expr.func_index;
        const child_fn = &self.program.functions.items[child];
        if (active_mask == null and !hasDceRootOp(child_fn)) {
            if (child_fn.singleBlockRet()) |ret_val| {
                if (is_list) {
                    if (ret_val == 0) return cols[0];
                } else if (pickColumn(self.program, child, ret_val)) |idx| {
                    if (idx < cols.len and cols[idx] != ssa.no_value) return cols[idx];
                    return null;
                }
            }
        }
        const dt = fallback_dt orelse (closureResultDt(self.program, self.tt, child) orelse return null);
        // Pure row-invariant scalar expression (e.g. `filter true` or `sort 0`) broadcasts directly.
        if (active_mask == null and !hasDceRootOp(child_fn)) {
            if (child_fn.singleBlockRet()) |ret_val| {
                if (anchor) |anc| {
                    if (try self.scalarFallbackValue(expr, 0, ret_val)) |scalar| {
                        return try self.append(.{
                            .tag = .col_constant,
                            .a = anc,
                            .b = scalar,
                            .data = ssa.Op.applyData(dt, closureReturnsOption(self.program, self.tt, child)),
                        }, ssa.opaque_object);
                    }
                }
            }
        }
        return self.tryBuildRowApply(expr, cols, &.{}, dt, null, is_list, elem_ty, anchor, active_mask);
    }

    fn tryBuildRowApply(
        self: *Lowerer,
        expr: RowExpr,
        cols: []const ssa.ValueId,
        dep_cols: []const ssa.ValueId,
        result_dt: obj_mod.DataType,
        ret_value: ?ssa.ValueId,
        is_list: bool,
        elem_ty: type_table.TypeId,
        anchor: ?ssa.ValueId,
        active_mask: ?ssa.ValueId,
    ) !?ssa.ValueId {
        const a = self.program.allocator;
        const cap_slots = expr.captures.slice(self.plan.captures.items);

        var accessed: std.ArrayList(u32) = .empty;
        defer accessed.deinit(a);
        var accessed_deps: std.ArrayList(u32) = .empty;
        defer accessed_deps.deinit(a);

        const synth = (try synthesizeColumnFn(
            self.program,
            expr.func_index,
            dep_cols.len,
            cap_slots.len,
            &accessed,
            &accessed_deps,
            ret_value,
            is_list,
            elem_ty,
            anchor != null,
        )) orelse return null;

        var inputs: std.ArrayList(ssa.ValueId) = .empty;
        defer inputs.deinit(a);
        if (synth.uses_dummy_anchor) {
            try inputs.append(a, anchor.?);
        } else {
            for (accessed.items) |p| {
                if (p >= cols.len or cols[p] == ssa.no_value) return null;
                try inputs.append(a, cols[p]);
            }
            for (accessed_deps.items) |d| {
                try inputs.append(a, dep_cols[d]);
            }
        }
        if (active_mask) |m| try inputs.append(a, m);

        const closure_val = try self.emitClosure(expr, synth.func_index);
        const in_extra = try self.addExtra(inputs.items);
        const nullable = closureReturnsOption(self.program, self.tt, synth.func_index);
        const g_fn = &self.program.functions.items[synth.func_index];
        const has_effects = g_fn.effects.hasSideEffectsOrTraps() or hasDceRootOp(g_fn);
        return try self.append(.{
            .tag = .col_apply,
            .a = closure_val,
            .b = in_extra,
            .c = @intCast(inputs.items.len),
            .data = ssa.Op.applyDataWithMask(result_dt, nullable, has_effects, active_mask != null),
        }, ssa.opaque_object);
    }

    const CoalescedColumn = struct {
        col: ssa.ValueId,
        source_col: ?u32 = null,
        source_dep: ?usize = null,
    };

    fn buildProjectionCoalesce(
        self: *Lowerer,
        expr: RowExpr,
        cols: []const ssa.ValueId,
        dep_cols: []const ssa.ValueId,
        result_dt: obj_mod.DataType,
        ret_value: ssa.ValueId,
    ) !?CoalescedColumn {
        const child = expr.func_index;
        const f = &self.program.functions.items[child];
        const starts = f.block_starts.items;
        if (starts.len != 4) return null;
        if (ret_value >= f.codes.items.len or f.codes.items[ret_value].tag != .arg) return null;
        if (ssa.isNullable(self.tt, f.types.items[ret_value])) return null;
        const join_block = f.blockOf(ret_value);
        if (join_block != starts.len - 1 or starts[join_block] != ret_value) return null;

        const entry_end = f.blockEnd(0);
        if (entry_end == 0) return null;
        const branch = f.codes.items[entry_end - 1];
        if (branch.tag != .branch) return null;
        const targets = branch.branchTargets();

        const then_arg = jumpArgTo(f, targets.then_block, join_block) orelse return null;
        const else_arg = jumpArgTo(f, targets.else_block, join_block) orelse return null;
        for (f.blockStart(targets.then_block)..f.blockEnd(targets.then_block) - 1) |oi| {
            if (!f.codes.items[oi].isSpeculatable(f.types.items[oi], true)) return null;
        }
        for (f.blockStart(targets.else_block)..f.blockEnd(targets.else_block) - 1) |oi| {
            if (oi == else_arg) continue;
            if (!f.codes.items[oi].isSpeculatable(f.types.items[oi], true)) return null;
        }

        const cond = f.codes.items[branch.operand()];
        if (cond.tag != .eq) return null;
        const option_value = if (isZeroConst(f.codes.items[cond.pair().first]))
            cond.pair().second
        else if (isZeroConst(f.codes.items[cond.pair().second]))
            cond.pair().first
        else
            return null;

        const unbox = f.codes.items[else_arg];
        if (unbox.tag != .unbox or unbox.operand() != option_value) return null;
        var source_col: ?u32 = null;
        var source_dep: ?usize = null;
        const option_col: ssa.ValueId = if (pickColumn(self.program, child, option_value)) |col_idx| blk: {
            if (col_idx >= cols.len or cols[col_idx] == ssa.no_value) return null;
            source_col = col_idx;
            break :blk cols[col_idx];
        } else if (option_value >= 1 and option_value <= dep_cols.len) blk: {
            source_dep = option_value - 1;
            break :blk dep_cols[option_value - 1];
        } else return null;

        const fallback = (try self.scalarFallbackValue(expr, dep_cols.len, then_arg)) orelse return null;
        const col = try self.append(.{
            .tag = .col_coalesce,
            .a = option_col,
            .b = fallback,
            .data = @backingInt(result_dt),
        }, ssa.opaque_object);
        return .{ .col = col, .source_col = source_col, .source_dep = source_dep };
    }

    fn scalarFallbackValue(
        self: *Lowerer,
        expr: RowExpr,
        dep_count: usize,
        value: ssa.ValueId,
    ) !?ssa.ValueId {
        const f = &self.program.functions.items[expr.func_index];
        const map_buf = try self.program.allocator.alloc(ssa.ValueId, f.codes.items.len);
        defer self.program.allocator.free(map_buf);
        @memset(map_buf, std.math.maxInt(ssa.ValueId));
        const saved_len = self.out.codes.items.len;
        const saved_extra = self.out.extra.items.len;
        const res = try self.cloneScalarValue(expr, dep_count, value, map_buf);
        if (res == null) {
            self.out.codes.shrinkRetainingCapacity(saved_len);
            self.out.types.shrinkRetainingCapacity(saved_len);
            self.out.origins.shrinkRetainingCapacity(saved_len);
            self.out.extra.shrinkRetainingCapacity(saved_extra);
        }
        return res;
    }

    fn cloneScalarValue(
        self: *Lowerer,
        expr: RowExpr,
        dep_count: usize,
        value: ssa.ValueId,
        map_buf: []ssa.ValueId,
    ) !?ssa.ValueId {
        if (value >= map_buf.len) return null;
        if (map_buf[value] != std.math.maxInt(ssa.ValueId)) return map_buf[value];
        const f = &self.program.functions.items[expr.func_index];
        const op = f.codes.items[value];
        switch (op.tag) {
            .const_val, .const_str, .get_slot => {
                const cloned = try self.out.addOp(self.program.allocator, op, f.origins.items[value], f.types.items[value]);
                map_buf[value] = cloned;
                return cloned;
            },
            .arg => {
                const cap_slots = expr.captures.slice(self.plan.captures.items);
                if (value <= dep_count or value - 1 - dep_count >= cap_slots.len) return null;
                const cloned = self.inputs[cap_slots[value - 1 - dep_count]];
                map_buf[value] = cloned;
                return cloned;
            },
            else => {
                if (!op.isSpeculatable(f.types.items[value], true)) return null;
                var dependencies = f.iterateValuesConst(op);
                while (dependencies.next()) |dep| {
                    if ((try self.cloneScalarValue(expr, dep_count, dep, map_buf)) == null) return null;
                }
                const cloned = try self.out.appendRemapped(
                    self.program.allocator,
                    f,
                    op,
                    if (f.origins.items[value] == Atom.root) self.origin else f.origins.items[value],
                    f.types.items[value],
                    map_buf,
                );
                map_buf[value] = cloned;
                return cloned;
            },
        }
    }
};

// Shared physical kernel & row-function synthesis helpers

fn emitMakeTableCols(
    allocator: std.mem.Allocator,
    out: *ssa.Function,
    origin: Atom,
    row_ty: type_table.TypeId,
    row_keys: ssa.ValueId,
    lineage_source: ssa.ValueId,
    column_keys: []const ssa.ValueId,
    column_presentations: []const ssa.ValueId,
    values: []const ssa.ValueId,
) !ssa.ValueId {
    var payload: std.ArrayList(ssa.ValueId) = .empty;
    defer payload.deinit(allocator);
    try payload.ensureTotalCapacity(allocator, 1 + 3 * values.len);
    payload.appendAssumeCapacity(lineage_source);
    payload.appendSliceAssumeCapacity(column_keys);
    payload.appendSliceAssumeCapacity(column_presentations);
    payload.appendSliceAssumeCapacity(values);
    const extra = try out.addExtra(allocator, payload.items);
    return out.addOp(allocator, .{
        .tag = .make_table_cols,
        .a = row_keys,
        .b = extra,
        .c = @intCast(payload.items.len),
        .data = @backingInt(row_ty),
    }, origin, ssa.opaque_object);
}

fn lowerNest(
    a: std.mem.Allocator,
    out: *ssa.Function,
    inner_table_ty: type_table.TypeId,
    input_fields: []const type_table.Field,
    sorted_cols: []const ssa.ValueId,
    input_programs: []const ssa.ValueId,
    starts: ssa.ValueId,
    types: *const type_table.Table,
    origin: Atom,
) !ssa.ValueId {
    const sub_row = types.unfolded(types.get(types.unfolded(inner_table_ty)).table);
    const sub_fields = types.get(sub_row).record.fields;
    const m = sub_fields.len;
    const extra = try a.alloc(ssa.ValueId, 2 * m);
    defer a.free(extra);
    var plain: ?ssa.ValueId = null;
    for (sub_fields, 0..) |sf, wi| {
        const in_written = type_table.Table.writtenIndexOfName(input_fields, sf.name).?;
        const in_canonical = types.canonicalIndex(input_fields, in_written);
        const slot = types.canonicalIndex(sub_fields, wi);
        extra[slot] = sorted_cols[in_canonical];
        extra[m + slot] = if (in_canonical < input_programs.len) input_programs[in_canonical] else plain orelse blk: {
            plain = try out.addOp(a, .{ .tag = .const_val, .data = 0 }, origin, ssa.opaque_object);
            break :blk plain.?;
        };
    }
    const cols_extra = try out.addExtra(a, extra);
    return out.addOp(a, .{
        .tag = .col_nest,
        .a = starts,
        .b = cols_extra,
        .c = @intCast(extra.len),
        .data = @backingInt(sub_row),
    }, origin, ssa.opaque_object);
}

fn pickColumn(program: *const ssa.Program, child: u32, value_id: ssa.ValueId) ?u32 {
    const codes = program.functions.items[child].codes.items;
    if (value_id >= codes.len) return null;
    const op = codes[value_id];
    if (op.tag == .get_field and op.access().receiver == 0) return op.access().index;
    if (op.tag == .select) {
        const then_column = pickColumn(program, child, op.b) orelse return null;
        const else_column = pickColumn(program, child, op.c) orelse return null;
        if (then_column == else_column and exprIsSpeculatable(program, child, op.a, 0)) return then_column;
    }
    return null;
}

fn exprIsSpeculatable(program: *const ssa.Program, child: u32, value_id: ssa.ValueId, depth: u8) bool {
    if (depth > 32) return false;
    const f = &program.functions.items[child];
    if (value_id >= f.codes.items.len) return false;
    const op = f.codes.items[value_id];
    if (op.tag == .arg) return true;
    if (!op.isSpeculatable(f.types.items[value_id], f.owner == .cell)) return false;
    var iter = f.iterateValuesConst(op);
    while (iter.next()) |dep| {
        if (!exprIsSpeculatable(program, child, dep, depth + 1)) return false;
    }
    return true;
}

fn laneFunction(program: *ssa.Program, child: u32, lane: ssa.ValueId) !u32 {
    const index = try program.cloneFunction(child);
    for (program.functions.items[index].codes.items) |*op| {
        if (op.tag == .ret) op.a = lane;
    }
    return index;
}

fn reducerKeepsFormat(reducer: obj_mod.Reducer) bool {
    return switch (reducer) {
        .sum, .min, .max, .avg, .median, .lag, .lead => true,
        .count, .count_distinct, .product, .all, .any, .stddev, .variance => false,
    };
}

fn pickedColumnProgram(program: *const ssa.Program, child: u32, b: *const Bundle) ?ssa.ValueId {
    const ret = program.functions.items[child].singleBlockRet() orelse return null;
    const column = pickColumn(program, child, ret) orelse return null;
    if (column >= b.meta.len) return null;
    const pres = b.meta.items(.presentation)[column];
    return if (pres == ssa.no_value) null else pres;
}

fn closureResultDt(program: *const ssa.Program, tt: *const type_table.Table, child: u32) ?obj_mod.DataType {
    const f = &program.functions.items[child];
    for (f.codes.items, 0..) |op, index| switch (op.tag) {
        .ret => return ssa.dataTypeOf(tt, f.types.items[op.operand()]),
        .tail_call, .tail_call_self => return ssa.dataTypeOf(tt, f.types.items[index]),
        else => {},
    };
    return null;
}

fn closureReturnsOption(program: *const ssa.Program, tt: *const type_table.Table, child: u32) bool {
    const function = &program.functions.items[child];
    for (function.codes.items, 0..) |op, index| switch (op.tag) {
        .ret => if (ssa.isNullable(tt, function.types.items[index]) or ssa.isNullable(tt, function.types.items[op.operand()])) return true,
        .tail_call, .tail_call_self => if (ssa.isNullable(tt, function.types.items[index])) return true,
        else => {},
    };
    return false;
}

fn jumpArgTo(f: *const ssa.Function, from_block: u32, to_block: u32) ?ssa.ValueId {
    const end = f.blockEnd(from_block);
    if (end <= f.blockStart(from_block)) return null;
    const jump = f.codes.items[end - 1];
    if (jump.tag != .jump or jump.jumpTarget() != to_block) return null;
    const args = jump.extra(f);
    if (args.len != 1) return null;
    return args[0];
}

fn isZeroConst(op: ssa.Op) bool {
    return op.tag == .const_val and op.literalBits() == 0;
}

const SynthResult = struct {
    func_index: u32,
    uses_dummy_anchor: bool = false,
};

/// Synthesizes a column-arg variant of row-closure body `child`.
/// Returns `null` only when `$row` escapes as a whole record (handled via `wholeRowApply`).
/// When neither `$row` nor any dep is read (e.g. effectful row-invariant expression) and
/// `allow_dummy_anchor` is true, synthesizes a 1-dummy-column wrapper so `col_apply` runs per row
/// without forcing `snapshotTable`.
fn synthesizeColumnFn(
    program: *ssa.Program,
    child: u32,
    dep_len: usize,
    cap_len: usize,
    accessed_out: *std.ArrayList(u32),
    accessed_deps_out: ?*std.ArrayList(u32),
    ret_value: ?ssa.ValueId,
    is_list: bool,
    elem_ty: type_table.TypeId,
    allow_dummy_anchor: bool,
) !?SynthResult {
    const a = program.allocator;
    const child_fn = &program.functions.items[child];
    const fcodes = child_fn.codes.items;
    const ftypes = child_fn.types.items;
    const is_multi_block = child_fn.block_starts.items.len > 1;

    var arg_count: usize = 0;
    for (fcodes) |op| {
        if (op.tag != .arg) break;
        arg_count += 1;
    }
    if (arg_count != 1 + dep_len + cap_len) return null;

    const needed = try a.alloc(bool, fcodes.len);
    defer a.free(needed);
    var final_src: ssa.ValueId = 0;

    const keep_all = is_multi_block or (ret_value == null and child_fn.singleBlockRet() == null);
    if (keep_all) {
        if (ret_value != null and child_fn.singleRet() == null) return null;
        @memset(needed, true);
    } else {
        const orig_ret = child_fn.singleBlockRet();
        final_src = ret_value orelse orig_ret orelse return null;
        @memset(needed, false);
        needed[final_src] = true;
        // Include side-effecting or trapping ops in the cone so they stay in order without forcing
        // whole-row fallback.
        for (fcodes, 0..) |op, i| {
            if (op.tag == .arg or op.tag == .ret) continue;
            if (op.isDceRoot(ftypes[i])) needed[i] = true;
        }
        var dependency_index = fcodes.len;
        while (dependency_index > 0) {
            dependency_index -= 1;
            if (!needed[dependency_index]) continue;
            var dependencies = child_fn.iterateValuesConst(fcodes[dependency_index]);
            while (dependencies.next()) |dependency| needed[dependency] = true;
        }
    }

    var col_slot = std.AutoHashMap(u32, usize).init(a);
    defer col_slot.deinit();
    var col_types: std.ArrayList(type_table.TypeId) = .empty;
    defer col_types.deinit(a);
    if (is_list) {
        if (dep_len != 0) return null;
        for (fcodes) |op| if (op.tag == .get_field and op.access().receiver == 0) return null;
        try accessed_out.append(a, 0);
        try col_types.append(a, if (ftypes.len > 0) ftypes[0] else elem_ty);
    } else {
        if (!keep_all and final_src == 0) return null;
        for (fcodes, 0..) |op, i| {
            if (!needed[i]) continue;
            if (op.tag == .get_field and op.access().receiver == 0) {
                const idx = op.access().index;
                if (!col_slot.contains(idx)) {
                    try col_slot.put(idx, accessed_out.items.len);
                    try accessed_out.append(a, idx);
                    try col_types.append(a, ftypes[i]);
                }
                continue;
            }
            var iter = child_fn.iterateValuesConst(op);
            while (iter.next()) |v| {
                if (v == 0) return null;
            }
        }
    }

    const c = accessed_out.items.len;
    var dep_map = try a.alloc(u32, dep_len);
    defer a.free(dep_map);
    @memset(dep_map, std.math.maxInt(u32));
    var used_deps: usize = 0;
    for (0..dep_len) |d| {
        if (!needed[1 + d]) continue;
        dep_map[d] = @intCast(c + used_deps);
        used_deps += 1;
        if (accessed_deps_out) |out_deps| try out_deps.append(a, @intCast(d));
    }

    const uses_dummy_anchor = (c + used_deps == 0);
    if (uses_dummy_anchor and !allow_dummy_anchor) return null;
    const leading_cols: usize = if (uses_dummy_anchor) 1 else c;

    var g: ssa.Function = .{ .owner = .lambda, .effects = child_fn.effects };
    errdefer g.deinit(a);
    _ = try g.startBlock(a);
    const fmap = try a.alloc(ssa.ValueId, fcodes.len);
    defer a.free(fmap);

    if (uses_dummy_anchor) {
        _ = try g.addOp(a, .{ .tag = .arg }, .root, ssa.opaque_object);
    } else {
        for (0..c) |k| {
            _ = try g.addOp(a, .{ .tag = .arg }, .root, col_types.items[k]);
        }
        for (0..dep_len) |d| {
            if (dep_map[d] != std.math.maxInt(u32)) {
                _ = try g.addOp(a, .{ .tag = .arg }, .root, ftypes[1 + d]);
            }
        }
    }
    for (0..cap_len) |j| {
        _ = try g.addOp(a, .{ .tag = .arg }, .root, ftypes[1 + dep_len + j]);
    }
    fmap[0] = 0;
    for (0..dep_len) |d| fmap[1 + d] = dep_map[d];
    for (0..cap_len) |j| fmap[1 + dep_len + j] = @intCast(leading_cols + used_deps + j);

    if (keep_all) {
        const starts = child_fn.block_starts.items;
        for (0..starts.len) |bi| {
            if (bi > 0) _ = try g.startBlock(a);
            const b_start = if (bi == 0) arg_count else starts[bi];
            const b_end = child_fn.blockEnd(@intCast(bi));
            for (b_start..b_end) |i| {
                const op = fcodes[i];
                if (op.tag == .get_field and op.access().receiver == 0) {
                    fmap[i] = @intCast(col_slot.get(op.access().index).?);
                    continue;
                }
                if (op.tag == .ret and ret_value != null) {
                    fmap[i] = try g.addOp(a, .{ .tag = .ret, .a = fmap[ret_value.?] }, child_fn.origins.items[i], .void);
                    continue;
                }
                fmap[i] = try g.appendRemapped(a, child_fn, op, child_fn.origins.items[i], ftypes[i], fmap);
            }
        }
    } else {
        for (fcodes[arg_count..], arg_count..) |op, i| {
            if (!needed[i] or op.tag == .ret) continue;
            if (op.tag == .get_field and op.access().receiver == 0) {
                fmap[i] = @intCast(col_slot.get(op.access().index).?);
                continue;
            }
            fmap[i] = try g.appendRemapped(a, child_fn, op, child_fn.origins.items[i], ftypes[i], fmap);
        }
        _ = try g.addOp(a, .{ .tag = .ret, .a = fmap[final_src] }, .root, .void);
    }

    try program.functions.append(a, g);
    return .{
        .func_index = @intCast(program.functions.items.len - 1),
        .uses_dummy_anchor = uses_dummy_anchor,
    };
}

fn emitIntrinsic(
    a: std.mem.Allocator,
    out: *ssa.Function,
    origin: Atom,
    comptime name: []const u8,
    args: []const ssa.ValueId,
    ty: type_table.TypeId,
) !ssa.ValueId {
    const start = try out.addExtra(a, args);
    return out.addOp(a, .{
        .tag = .call_native,
        .a = 0,
        .b = start,
        .c = @intCast(args.len),
        .data = comptime native_mod.lookupShort(name).?,
    }, origin, ty);
}

fn hasDceRootOp(f: *const ssa.Function) bool {
    for (f.codes.items, f.types.items) |op, ty| {
        if (op.tag == .arg or op.tag == .ret) continue;
        if (op.isDceRoot(ty)) return true;
    }
    return false;
}
