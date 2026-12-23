//! Logical query plan optimization pass (`plan` stage): plan ownership isolation,
//! single-use `exec_plan` fusion, redundant stage elimination, predicate pushdown, and
//! top-down column pruning.

const std = @import("std");
const obj_mod = @import("../runtime/object.zig");
const plan_mod = @import("../ir/plan.zig");
const ssa = @import("../ir/ssa.zig");
const type_table = @import("../runtime/type_table.zig");

const Plan = plan_mod.Plan;
const PlanId = plan_mod.PlanId;
const NodeId = plan_mod.NodeId;
const InputSlot = plan_mod.InputSlot;
const ColMask = plan_mod.ColMask;

pub fn run(program: *ssa.Program, types: *const type_table.Table, allocator: std.mem.Allocator) !void {
    if (program.plans.items.len == 0) return;

    try ensureUniquePlanOwnership(program, allocator);

    const fn_count = program.functions.items.len;
    for (0..fn_count) |fi| {
        try fusePlansInFunction(program, @intCast(fi), allocator);
    }

    // Collect reachable plan ids after fusion, then optimize each plan.
    var seen_plans = try allocator.alloc(bool, program.plans.items.len);
    defer allocator.free(seen_plans);
    @memset(seen_plans, false);

    for (program.functions.items) |*func| {
        for (func.codes.items) |op| {
            if (op.tag != .exec_plan) continue;
            const pid = op.planId();
            if (pid < seen_plans.len and !seen_plans[pid]) {
                seen_plans[pid] = true;
                try optimizePlan(program, pid, types, allocator);
            }
        }
    }

    _ = try program.pruneUnreachable(null);
}

/// Ensures no two `exec_plan` ops share the same `PlanId` (which can happen after `inline`
/// duplicates a callee containing `exec_plan`), so per-plan mutations stay isolated.
fn ensureUniquePlanOwnership(program: *ssa.Program, allocator: std.mem.Allocator) !void {
    var claimed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, program.plans.items.len);
    defer claimed.deinit(allocator);

    for (program.functions.items) |*func| {
        for (func.codes.items) |*op| {
            if (op.tag != .exec_plan) continue;
            const pid = op.planId();
            if (pid >= program.plans.items.len) continue;
            if (pid < claimed.bit_length and claimed.isSet(pid)) {
                var cloned = try program.plans.items[pid].clone(program.allocator);
                errdefer cloned.deinit(program.allocator);
                const new_pid = try program.addPlan(cloned);
                op.a = new_pid;
            } else if (pid < claimed.bit_length) {
                claimed.set(pid);
            }
        }
    }
}

// Cross-op plan fusion

fn fusePlansInFunction(program: *ssa.Program, fi: u32, allocator: std.mem.Allocator) !void {
    const func = &program.functions.items[fi];
    var has_exec_plan = false;
    for (func.codes.items) |op| {
        if (op.tag == .exec_plan) {
            has_exec_plan = true;
            break;
        }
    }
    if (!has_exec_plan) return;

    const code_len = func.codes.items.len;
    const dropped = try allocator.alloc(bool, code_len);
    defer allocator.free(dropped);
    @memset(dropped, false);

    const uses = try allocator.alloc(u32, code_len);
    defer allocator.free(uses);

    var any_fused = false;
    var progress = true;
    while (progress) {
        progress = false;
        @memset(uses, 0);
        for (func.codes.items, 0..) |op, idx| {
            if (dropped[idx]) continue;
            var it = func.iterateValuesConst(op);
            while (it.next()) |v| {
                if (v < uses.len) uses[v] += 1;
            }
        }

        const block_count = func.block_starts.items.len;
        for (0..block_count) |bi| {
            const b_start = func.blockStart(@intCast(bi));
            const b_end = func.blockEnd(@intCast(bi));
            var v2 = b_start;
            while (v2 < b_end) : (v2 += 1) {
                if (dropped[v2]) continue;
                const op2 = func.codes.items[v2];
                if (op2.tag != .exec_plan) continue;
                const pid2 = op2.planId();
                const inputs2 = op2.extra(func);

                // Look for any scan node in P2 whose input is an earlier single-use `exec_plan`
                // in the same block.
                const match = findFusibleScan(
                    program,
                    func,
                    pid2,
                    inputs2,
                    b_start,
                    v2,
                    uses,
                    dropped,
                ) orelse continue;

                try splicePlanInto(program, fi, v2, match.scan_node, match.v1, allocator);
                dropped[match.v1] = true;
                any_fused = true;
                progress = true;
                break;
            }
            if (progress) break;
        }
    }

    if (!any_fused) return;

    var rw = try ssa.Rewriter.init(program, fi);
    defer rw.deinit();
    for (0..code_len) |idx| {
        _ = try rw.advanceBlocks(idx);
        if (dropped[idx]) continue;
        _ = try rw.copyOp(@intCast(idx));
    }
    try rw.finishBlocks();
    rw.commit();
}

const FusibleScan = struct {
    scan_node: NodeId,
    v1: ssa.ValueId,
};

fn findFusibleScan(
    program: *const ssa.Program,
    func: *const ssa.Function,
    pid2: PlanId,
    inputs2: []const ssa.ValueId,
    b_start: u32,
    v2: u32,
    uses: []const u32,
    dropped: []const bool,
) ?FusibleScan {
    const p2 = &program.plans.items[pid2];
    if (p2.root == plan_mod.no_node) return null;
    return findFusibleScanNode(program, func, p2, p2.root, inputs2, b_start, v2, uses, dropped);
}

fn findFusibleScanNode(
    program: *const ssa.Program,
    func: *const ssa.Function,
    p2: *const Plan,
    node_id: NodeId,
    inputs2: []const ssa.ValueId,
    b_start: u32,
    v2: u32,
    uses: []const u32,
    dropped: []const bool,
) ?FusibleScan {
    switch (p2.nodes.items[node_id]) {
        .scan => |s| {
            if (s.input >= inputs2.len) return null;
            const v1 = inputs2[s.input];
            if (v1 < b_start or v1 >= v2) return null;
            if (dropped[v1]) return null;
            const op1 = func.codes.items[v1];
            if (op1.tag != .exec_plan) return null;
            if (uses[v1] != 1) return null;
            // Ensure this `InputSlot` is not referenced more than once inside `p2` (e.g. self-join
            // or also captured by a row expression).
            if (countPlanInputRefs(p2, p2.root, s.input) != 1) return null;

            const pid1 = op1.planId();
            if (planHasEffectsOrTraps(program, pid1)) {
                if (hasInterveningBarrier(program, func, v1, v2, dropped)) return null;
            }
            return .{ .scan_node = node_id, .v1 = v1 };
        },
        .filter => |f| return findFusibleScanNode(program, func, p2, f.input, inputs2, b_start, v2, uses, dropped),
        .map => |m| return findFusibleScanNode(program, func, p2, m.input, inputs2, b_start, v2, uses, dropped),
        .project => |p| return findFusibleScanNode(program, func, p2, p.input, inputs2, b_start, v2, uses, dropped),
        .project_row => |p| return findFusibleScanNode(program, func, p2, p.input, inputs2, b_start, v2, uses, dropped),
        .sort => |s| return findFusibleScanNode(program, func, p2, s.input, inputs2, b_start, v2, uses, dropped),
        .aggregate => |a| return findFusibleScanNode(program, func, p2, a.input, inputs2, b_start, v2, uses, dropped),
        .group => |g| return findFusibleScanNode(program, func, p2, g.input, inputs2, b_start, v2, uses, dropped),
        .running => |r| return findFusibleScanNode(program, func, p2, r.input, inputs2, b_start, v2, uses, dropped),
        .distinct => |d| return findFusibleScanNode(program, func, p2, d.input, inputs2, b_start, v2, uses, dropped),
        .join => |j| {
            if (findFusibleScanNode(program, func, p2, j.left, inputs2, b_start, v2, uses, dropped)) |m| return m;
            return findFusibleScanNode(program, func, p2, j.right, inputs2, b_start, v2, uses, dropped);
        },
    }
}

fn countPlanInputRefs(p: *const Plan, node_id: NodeId, slot: InputSlot) u32 {
    var count: u32 = 0;
    const countRowExpr = struct {
        fn run(plan: *const Plan, expr: plan_mod.RowExpr, target: InputSlot) u32 {
            var c: u32 = 0;
            for (expr.captures.slice(plan.captures.items)) |cap| {
                if (cap == target) c += 1;
            }
            return c;
        }
    }.run;
    switch (p.nodes.items[node_id]) {
        .scan => |s| if (s.input == slot) {
            count += 1;
        },
        .filter => |f| {
            count += countPlanInputRefs(p, f.input, slot);
            count += countRowExpr(p, f.predicate, slot);
        },
        .map => |m| {
            count += countPlanInputRefs(p, m.input, slot);
            count += countRowExpr(p, m.func, slot);
        },
        .project => |pr| {
            count += countPlanInputRefs(p, pr.input, slot);
            for (pr.cols.slice(p.project_cols.items)) |col| {
                if (col.presentation == slot) count += 1;
                switch (col.value) {
                    .pick => {},
                    .expr => |e| count += countRowExpr(p, e, slot),
                }
            }
        },
        .project_row => |pr| {
            count += countPlanInputRefs(p, pr.input, slot);
            count += countRowExpr(p, pr.func, slot);
        },
        .sort => |s| {
            count += countPlanInputRefs(p, s.input, slot);
            for (s.keys.slice(p.sort_keys.items)) |k| count += countRowExpr(p, k.expr, slot);
        },
        .aggregate => |a| {
            count += countPlanInputRefs(p, a.input, slot);
            if (a.value) |e| count += countRowExpr(p, e, slot);
        },
        .group => |g| {
            count += countPlanInputRefs(p, g.input, slot);
            for (g.fields.slice(p.group_fields.items)) |field| switch (field) {
                .key => |e| count += countRowExpr(p, e, slot),
                .aggregate => |ag| if (ag.value) |e| {
                    count += countRowExpr(p, e, slot);
                },
                .nest => {},
            };
        },
        .running => |r| {
            count += countPlanInputRefs(p, r.input, slot);
            for (r.fields.slice(p.running_fields.items)) |field| switch (field) {
                .keep => {},
                .aggregate => |ag| if (ag.value) |e| {
                    count += countRowExpr(p, e, slot);
                },
            };
            for (r.keys.slice(p.key_exprs.items)) |k| count += countRowExpr(p, k.expr, slot);
        },
        .distinct => |d| count += countPlanInputRefs(p, d.input, slot),
        .join => |j| {
            count += countPlanInputRefs(p, j.left, slot);
            count += countPlanInputRefs(p, j.right, slot);
        },
    }
    return count;
}

/// Splices `v1`'s plan into `v2`'s plan at `scan_node`, compacts unused input slots (dropping the
/// consumed `v1` operand), and updates `v2`'s extra input list in place.
fn splicePlanInto(
    program: *ssa.Program,
    fi: u32,
    v2: ssa.ValueId,
    scan_node: NodeId,
    v1: ssa.ValueId,
    allocator: std.mem.Allocator,
) !void {
    const func = &program.functions.items[fi];
    const pid1 = func.codes.items[v1].planId();
    const pid2 = func.codes.items[v2].planId();

    // Clone `p1` before mutating `p2` so `p1` and `p2` never alias (and `p1` can be cleared).
    var p1_copy = try program.plans.items[pid1].clone(allocator);
    defer p1_copy.deinit(allocator);

    const p2 = &program.plans.items[pid2];
    const inputs2_slice = func.codes.items[v2].extra(func);
    const inputs1_slice = func.codes.items[v1].extra(func);
    const input_offset: u32 = @intCast(inputs2_slice.len);

    var combined = try std.ArrayList(ssa.ValueId).initCapacity(allocator, inputs2_slice.len + inputs1_slice.len);
    defer combined.deinit(allocator);
    combined.appendSliceAssumeCapacity(inputs2_slice);
    combined.appendSliceAssumeCapacity(inputs1_slice);

    const new_root1 = try plan_mod.spliceSubplan(p2, program.allocator, &p1_copy, input_offset);
    // Replace `scan_node` in place with `new_root1`'s payload so every parent edge stays valid.
    p2.nodes.items[scan_node] = p2.nodes.items[new_root1];
    p2.origins.items[scan_node] = p2.origins.items[new_root1];

    // Compact referenced `InputSlot`s so the dead `v1` input disappears from `v2`'s extra slice.
    const slot_map = try allocator.alloc(InputSlot, combined.items.len);
    defer allocator.free(slot_map);
    @memset(slot_map, plan_mod.no_input);

    var compact_inputs: std.ArrayList(ssa.ValueId) = .empty;
    defer compact_inputs.deinit(allocator);

    try compactPlanInputs(p2, p2.root, combined.items, slot_map, &compact_inputs, allocator);
    p2.input_count = @intCast(compact_inputs.items.len);

    const new_extra = try func.addExtra(program.allocator, compact_inputs.items);
    func.codes.items[v2].b = new_extra;
    func.codes.items[v2].c = @intCast(compact_inputs.items.len);

    // Neutralize `p1` so it holds no stale roots until `pruneUnreachable` compacts `program.plans`.
    program.plans.items[pid1].root = plan_mod.no_node;
    program.plans.items[pid1].input_count = 0;
}

fn remapInputSlot(
    slot: *InputSlot,
    combined: []const ssa.ValueId,
    slot_map: []InputSlot,
    compact_inputs: *std.ArrayList(ssa.ValueId),
    allocator: std.mem.Allocator,
) !void {
    if (slot.* == plan_mod.no_input) return;
    const old = slot.*;
    if (slot_map[old] == plan_mod.no_input) {
        const val = combined[old];
        // Deduplicate identical SSA values into one slot.
        for (compact_inputs.items, 0..) |existing, i| {
            if (existing == val) {
                slot_map[old] = @intCast(i);
                break;
            }
        }
        if (slot_map[old] == plan_mod.no_input) {
            slot_map[old] = @intCast(compact_inputs.items.len);
            try compact_inputs.append(allocator, val);
        }
    }
    slot.* = slot_map[old];
}

fn compactRowExprInputs(
    p: *Plan,
    expr: plan_mod.RowExpr,
    combined: []const ssa.ValueId,
    slot_map: []InputSlot,
    compact_inputs: *std.ArrayList(ssa.ValueId),
    allocator: std.mem.Allocator,
) !void {
    for (expr.captures.sliceMut(p.captures.items)) |*cap| {
        try remapInputSlot(cap, combined, slot_map, compact_inputs, allocator);
    }
}

fn compactPlanInputs(
    p: *Plan,
    node_id: NodeId,
    combined: []const ssa.ValueId,
    slot_map: []InputSlot,
    compact_inputs: *std.ArrayList(ssa.ValueId),
    allocator: std.mem.Allocator,
) !void {
    switch (p.nodes.items[node_id]) {
        .scan => |*s| try remapInputSlot(&s.input, combined, slot_map, compact_inputs, allocator),
        .filter => |f| {
            try compactPlanInputs(p, f.input, combined, slot_map, compact_inputs, allocator);
            try compactRowExprInputs(p, f.predicate, combined, slot_map, compact_inputs, allocator);
        },
        .map => |m| {
            try compactPlanInputs(p, m.input, combined, slot_map, compact_inputs, allocator);
            try compactRowExprInputs(p, m.func, combined, slot_map, compact_inputs, allocator);
        },
        .project => |pr| {
            try compactPlanInputs(p, pr.input, combined, slot_map, compact_inputs, allocator);
            for (pr.cols.sliceMut(p.project_cols.items)) |*col| {
                try remapInputSlot(&col.presentation, combined, slot_map, compact_inputs, allocator);
                switch (col.value) {
                    .pick => {},
                    .expr => |e| try compactRowExprInputs(p, e, combined, slot_map, compact_inputs, allocator),
                }
            }
        },
        .project_row => |pr| {
            try compactPlanInputs(p, pr.input, combined, slot_map, compact_inputs, allocator);
            try compactRowExprInputs(p, pr.func, combined, slot_map, compact_inputs, allocator);
        },
        .sort => |s| {
            try compactPlanInputs(p, s.input, combined, slot_map, compact_inputs, allocator);
            for (s.keys.slice(p.sort_keys.items)) |k| {
                try compactRowExprInputs(p, k.expr, combined, slot_map, compact_inputs, allocator);
            }
        },
        .aggregate => |a| {
            try compactPlanInputs(p, a.input, combined, slot_map, compact_inputs, allocator);
            if (a.value) |e| try compactRowExprInputs(p, e, combined, slot_map, compact_inputs, allocator);
        },
        .group => |g| {
            try compactPlanInputs(p, g.input, combined, slot_map, compact_inputs, allocator);
            for (g.fields.slice(p.group_fields.items)) |field| switch (field) {
                .key => |e| try compactRowExprInputs(p, e, combined, slot_map, compact_inputs, allocator),
                .aggregate => |ag| if (ag.value) |e| try compactRowExprInputs(p, e, combined, slot_map, compact_inputs, allocator),
                .nest => {},
            };
        },
        .running => |r| {
            try compactPlanInputs(p, r.input, combined, slot_map, compact_inputs, allocator);
            for (r.fields.slice(p.running_fields.items)) |field| switch (field) {
                .keep => {},
                .aggregate => |ag| if (ag.value) |e| try compactRowExprInputs(p, e, combined, slot_map, compact_inputs, allocator),
            };
            for (r.keys.slice(p.key_exprs.items)) |k| {
                try compactRowExprInputs(p, k.expr, combined, slot_map, compact_inputs, allocator);
            }
        },
        .distinct => |d| try compactPlanInputs(p, d.input, combined, slot_map, compact_inputs, allocator),
        .join => |j| {
            try compactPlanInputs(p, j.left, combined, slot_map, compact_inputs, allocator);
            try compactPlanInputs(p, j.right, combined, slot_map, compact_inputs, allocator);
        },
    }
}

// Purity, effect, and column-usage analysis

fn isPureTotal(program: *const ssa.Program, func_index: u32) bool {
    if (func_index >= program.functions.items.len) return false;
    const func = &program.functions.items[func_index];
    if (func.effects.hasSideEffectsOrTraps()) return false;
    for (func.codes.items, func.types.items) |op, ty| {
        if (op.tag == .arg or op.tag == .ret or op.tag == .branch or op.tag == .jump) continue;
        if (op.isDceRoot(ty)) return false;
        switch (op.tag) {
            .exec_plan, .call, .tail_call, .call_self, .tail_call_self => return false,
            .div, .mod, .unbox, .assert, .perform, .@"resume", .get_slot, .set_slot, .handle_push, .handle_pop => return false,
            .call_native => if (op.a != 0) return false,
            .get_item, .get_at, .get_row, .get_row_at, .slice => return false,
            else => if (ssa.info(op.tag).effect == .decimal_trapping and ty == .decimal) return false,
        }
    }
    return true;
}

fn planHasEffectsOrTraps(program: *const ssa.Program, pid: PlanId) bool {
    if (pid >= program.plans.items.len) return true;
    const p = &program.plans.items[pid];
    if (p.root == plan_mod.no_node) return false;
    const Ctx = struct {
        program: *const ssa.Program,
        impure: bool = false,
    };
    var ctx: Ctx = .{ .program = program };
    p.forEachRowExpr(&ctx, struct {
        fn visit(c: *Ctx, expr: plan_mod.RowExpr) void {
            if (!c.impure and !isPureTotal(c.program, expr.func_index)) c.impure = true;
        }
    }.visit);
    return ctx.impure;
}

fn hasInterveningBarrier(
    program: *const ssa.Program,
    func: *const ssa.Function,
    v1: u32,
    v2: u32,
    dropped: []const bool,
) bool {
    var k = v1 + 1;
    while (k < v2) : (k += 1) {
        if (dropped[k]) continue;
        const op = func.codes.items[k];
        const ty = func.types.items[k];
        if (op.tag == .exec_plan) {
            if (planHasEffectsOrTraps(program, op.planId())) return true;
            continue;
        }
        if (op.isDceRoot(ty)) return true;
        switch (op.tag) {
            .call, .tail_call, .call_self, .tail_call_self, .div, .mod, .unbox, .assert, .perform, .@"resume", .get_slot, .set_slot, .handle_push, .handle_pop => return true,
            .call_native => if (op.a != 0) return true,
            .get_item, .get_at, .get_row, .get_row_at, .slice => return true,
            else => if (ssa.info(op.tag).effect == .decimal_trapping and ty == .decimal) return true,
        }
    }
    return false;
}

/// Returns the canonical column bitmask read from `$row` (`arg 0`) in `func_index`, or `null` if
/// `$row` escapes (is used anywhere other than as the receiver of `get_field`) or reads a slot >= 64.
fn rowExprColMask(program: *const ssa.Program, func_index: u32) ?ColMask {
    if (func_index >= program.functions.items.len) return null;
    const func = &program.functions.items[func_index];
    if (func.codes.items.len == 0 or func.codes.items[0].tag != .arg) return null;

    var mask: ColMask = 0;
    for (func.codes.items) |op| {
        if (op.tag == .get_field and op.a == 0) {
            const slot = op.access().index;
            if (slot >= 64) return null;
            mask |= plan_mod.colBit(slot);
            continue;
        }
        var it = func.iterateValuesConst(op);
        while (it.next()) |v| {
            if (v == 0) return null;
        }
    }
    return mask;
}

fn allSortKeysPure(program: *const ssa.Program, p: *const Plan, keys: plan_mod.Range(plan_mod.SortKey)) bool {
    for (keys.slice(p.sort_keys.items)) |k| {
        if (!isPureTotal(program, k.expr.func_index)) return false;
    }
    return true;
}

/// Strictly order-invariant reducers whose result is mathematically identical regardless of row
/// order. Floating-point/decimal `sum`/`product` and `avg`/`stddev`/`variance` are excluded
/// because rounding or overflow order can differ; `lag`/`lead` depend directly on row order.
fn isOrderInvariantReducer(reducer: obj_mod.Reducer, dt: obj_mod.DataType) bool {
    return switch (reducer) {
        .count, .min, .max, .all, .any, .count_distinct, .median => true,
        .sum, .product => dt == .int64,
        .avg, .lag, .lead, .stddev, .variance => false,
    };
}

fn nodeOutputType(p: *const Plan, node_id: NodeId, types: *const type_table.Table) type_table.TypeId {
    return switch (p.nodes.items[node_id]) {
        .scan => |s| types.unfolded(s.table_ty),
        .filter => |f| nodeOutputType(p, f.input, types),
        .sort => |s| nodeOutputType(p, s.input, types),
        .map => |m| types.unfolded(m.result_ty),
        .project => |pr| types.unfolded(pr.result_ty),
        .project_row => |pr| types.unfolded(pr.result_ty),
        .aggregate => |a| types.unfolded(a.result_ty),
        .distinct => |d| types.unfolded(d.result_ty),
        .group => |g| g.row_ty,
        .running => |r| r.row_ty,
        .join => |j| j.result_row,
    };
}

/// Returns the closed record type of `node_id`'s output rows when statically closed (<= 64 fields).
fn nodeClosedRow(p: *const Plan, node_id: NodeId, types: *const type_table.Table) ?struct {
    row_ty: type_table.TypeId,
    rec: type_table.RecordType,
} {
    const raw_row: type_table.TypeId = switch (p.nodes.items[node_id]) {
        .scan => |s| types.tableRow(s.table_ty) orelse return null,
        .filter => |f| return nodeClosedRow(p, f.input, types),
        .sort => |s| return nodeClosedRow(p, s.input, types),
        .project => |pr| types.tableRow(pr.result_ty) orelse return null,
        .project_row => |pr| types.tableRow(pr.result_ty) orelse return null,
        .distinct => |d| types.tableRow(d.result_ty) orelse return null,
        .group => |g| g.row_ty,
        .running => |r| r.row_ty,
        .join => |j| j.result_row,
        .map, .aggregate => return null,
    };
    const row_ty = types.unfolded(raw_row);
    const rec = types.recordType(row_ty) orelse return null;
    if (rec.tail != .none or rec.fields.len > 64) return null;
    return .{ .row_ty = row_ty, .rec = rec };
}

// Per-plan logical optimizations

fn optimizePlan(
    program: *ssa.Program,
    pid: PlanId,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
) !void {
    if (program.plans.items[pid].root == plan_mod.no_node) return;

    // Iterate structural rewrites to fixpoint (bounded for safety).
    var round: usize = 0;
    while (round < 16) : (round += 1) {
        var changed = false;
        program.plans.items[pid].root = try eliminateRedundantStages(
            program,
            pid,
            program.plans.items[pid].root,
            types,
            allocator,
            &changed,
        );
        program.plans.items[pid].root = try pushdownFilters(
            program,
            pid,
            program.plans.items[pid].root,
            types,
            &changed,
        );
        if (!changed) break;
    }

    // Final top-down column pruning pass annotates `needed_cols` on `scan`, `sort`, and `join`.
    const p = &program.plans.items[pid];
    propagateNeededCols(program, p, types, p.root, null);
}

fn eliminateRedundantStages(
    program: *ssa.Program,
    pid: PlanId,
    node_id: NodeId,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
    changed: *bool,
) !NodeId {
    const p = &program.plans.items[pid];
    switch (p.nodes.items[node_id]) {
        .scan => return node_id,
        .filter => |*f| {
            f.input = try eliminateRedundantStages(program, pid, f.input, types, allocator, changed);
            return node_id;
        },
        .map => |*m| {
            m.input = try eliminateRedundantStages(program, pid, m.input, types, allocator, changed);
            return node_id;
        },
        .project_row => |*pr| {
            pr.input = try eliminateRedundantStages(program, pid, pr.input, types, allocator, changed);
            return node_id;
        },
        .distinct => |*d| {
            d.input = try eliminateRedundantStages(program, pid, d.input, types, allocator, changed);
            return node_id;
        },
        .running => |*r| {
            r.input = try eliminateRedundantStages(program, pid, r.input, types, allocator, changed);
            return node_id;
        },
        .join => |*j| {
            j.left = try eliminateRedundantStages(program, pid, j.left, types, allocator, changed);
            j.right = try eliminateRedundantStages(program, pid, j.right, types, allocator, changed);
            return node_id;
        },
        .project => |*pr| {
            pr.input = try eliminateRedundantStages(program, pid, pr.input, types, allocator, changed);
            const in_row = nodeClosedRow(p, pr.input, types) orelse return node_id;
            const out_row_ty = types.unfolded(types.tableRow(pr.result_ty) orelse return node_id);
            if (in_row.row_ty != out_row_ty) return node_id;
            const cols = pr.cols.slice(p.project_cols.items);
            if (cols.len != in_row.rec.fields.len) return node_id;
            var seen: ColMask = 0;
            for (cols) |col| {
                if (col.presentation != plan_mod.no_input) return node_id;
                switch (col.value) {
                    .pick => |slot| {
                        if (slot != col.out_slot or slot >= 64) return node_id;
                        seen |= plan_mod.colBit(slot);
                    },
                    .expr => return node_id,
                }
            }
            if (seen != plan_mod.allColsMask(in_row.rec.fields.len)) return node_id;
            changed.* = true;
            return pr.input;
        },
        .sort => |*s| {
            s.input = try eliminateRedundantStages(program, pid, s.input, types, allocator, changed);
            // Fuse consecutive pure sorts: `sort B (sort A t)` -> `sort (B ++ A) t`.
            const child = p.nodes.items[s.input];
            if (child == .sort) {
                const s1 = child.sort;
                if (s.keys.len + s1.keys.len <= 64 and
                    allSortKeysPure(program, p, s.keys) and
                    allSortKeysPure(program, p, s1.keys))
                {
                    var combined = try std.ArrayList(plan_mod.SortKey).initCapacity(allocator, s.keys.len + s1.keys.len);
                    defer combined.deinit(allocator);
                    combined.appendSliceAssumeCapacity(s.keys.slice(p.sort_keys.items));
                    combined.appendSliceAssumeCapacity(s1.keys.slice(p.sort_keys.items));
                    const new_keys = try p.addSortKeys(program.allocator, combined.items);
                    p.nodes.items[node_id].sort.keys = new_keys;
                    p.nodes.items[node_id].sort.input = s1.input;
                    changed.* = true;
                }
            }
            return node_id;
        },
        .aggregate => |*a| {
            a.input = try eliminateRedundantStages(program, pid, a.input, types, allocator, changed);
            const child = p.nodes.items[a.input];
            if (child == .sort and
                isOrderInvariantReducer(a.reducer, a.dt) and
                (a.value == null or isPureTotal(program, a.value.?.func_index)) and
                allSortKeysPure(program, p, child.sort.keys))
            {
                a.input = child.sort.input;
                changed.* = true;
            }
            return node_id;
        },
        .group => |*g| {
            g.input = try eliminateRedundantStages(program, pid, g.input, types, allocator, changed);
            const child = p.nodes.items[g.input];
            if (child == .sort and allSortKeysPure(program, p, child.sort.keys)) {
                var order_invariant = true;
                for (g.fields.slice(p.group_fields.items)) |field| switch (field) {
                    .nest => {
                        order_invariant = false;
                        break;
                    },
                    .key => |e| if (!isPureTotal(program, e.func_index)) {
                        order_invariant = false;
                        break;
                    },
                    .aggregate => |ag| {
                        if (!isOrderInvariantReducer(ag.reducer, ag.dt) or
                            (ag.value != null and !isPureTotal(program, ag.value.?.func_index)))
                        {
                            order_invariant = false;
                            break;
                        }
                    },
                };
                if (order_invariant) {
                    g.input = child.sort.input;
                    changed.* = true;
                }
            }
            return node_id;
        },
    }
}

fn pushdownFilters(
    program: *ssa.Program,
    pid: PlanId,
    node_id: NodeId,
    types: *const type_table.Table,
    changed: *bool,
) !NodeId {
    // Re-fetch `p` after any call that might add a cloned child function (only mutates `program.functions`,
    // never `program.plans`, so `p` stays valid across `cloneAndRemapRowFields`).
    const p = &program.plans.items[pid];
    switch (p.nodes.items[node_id]) {
        .scan => return node_id,
        .map => |*m| {
            m.input = try pushdownFilters(program, pid, m.input, types, changed);
            return node_id;
        },
        .project => |*pr| {
            pr.input = try pushdownFilters(program, pid, pr.input, types, changed);
            return node_id;
        },
        .project_row => |*pr| {
            pr.input = try pushdownFilters(program, pid, pr.input, types, changed);
            return node_id;
        },
        .sort => |*s| {
            s.input = try pushdownFilters(program, pid, s.input, types, changed);
            return node_id;
        },
        .aggregate => |*a| {
            a.input = try pushdownFilters(program, pid, a.input, types, changed);
            return node_id;
        },
        .group => |*g| {
            g.input = try pushdownFilters(program, pid, g.input, types, changed);
            return node_id;
        },
        .running => |*r| {
            r.input = try pushdownFilters(program, pid, r.input, types, changed);
            return node_id;
        },
        .distinct => |*d| {
            d.input = try pushdownFilters(program, pid, d.input, types, changed);
            return node_id;
        },
        .join => |*j| {
            j.left = try pushdownFilters(program, pid, j.left, types, changed);
            j.right = try pushdownFilters(program, pid, j.right, types, changed);
            return node_id;
        },
        .filter => |*f| {
            f.input = try pushdownFilters(program, pid, f.input, types, changed);
            if (!isPureTotal(program, f.predicate.func_index)) return node_id;

            const child_id = f.input;
            switch (p.nodes.items[child_id]) {
                // 1. Push pure/total filter below pure sort (sort is stable).
                .sort => |*s| {
                    if (!allSortKeysPure(program, p, s.keys)) return node_id;
                    f.input = s.input;
                    s.input = try pushdownFilters(program, pid, node_id, types, changed);
                    changed.* = true;
                    return child_id;
                },
                // 2. Push pure/total filter below project when every read column is a direct `.pick`
                //    and all computed columns in the projection are pure/total.
                .project => |*pr| {
                    const pred_mask = rowExprColMask(program, f.predicate.func_index) orelse return node_id;
                    const in_row = nodeClosedRow(p, pr.input, types) orelse return node_id;
                    const cols = pr.cols.slice(p.project_cols.items);

                    var slot_map: [64]u32 = @splat(std.math.maxInt(u32));
                    for (cols) |col| {
                        switch (col.value) {
                            .pick => |in_slot| {
                                if (col.out_slot < 64) slot_map[col.out_slot] = in_slot;
                            },
                            .expr => |e| {
                                // Pushing a filter past a trapping or effectful column could suppress
                                // a trap or drop an effect on filtered-out rows.
                                if (!isPureTotal(program, e.func_index)) return node_id;
                            },
                        }
                    }

                    // Every column read by the predicate must map to a `.pick` input slot.
                    var m = pred_mask;
                    while (m != 0) {
                        const out_slot: usize = @ctz(m);
                        m &= m - 1;
                        if (slot_map[out_slot] == std.math.maxInt(u32)) return node_id;
                    }

                    const remapped_fn = try cloneAndRemapRowFields(program, f.predicate.func_index, &slot_map, in_row.row_ty);
                    f.predicate.func_index = remapped_fn;
                    f.input = pr.input;
                    pr.input = try pushdownFilters(program, pid, node_id, types, changed);
                    changed.* = true;
                    return child_id;
                },
                // 3. Push pure/total filter below join (`lookup` or `embed`) when every column read
                //    by the predicate comes from the left table.
                .join => |*j| {
                    const pred_mask = rowExprColMask(program, f.predicate.func_index) orelse return node_id;
                    const result_rec = types.recordType(j.result_row) orelse return node_id;
                    const left_rec = types.recordType(j.left_row) orelse return node_id;
                    const inner_written = if (j.lookup) result_rec.fields.len else result_rec.fields.len - 1;

                    var slot_map: [64]u32 = @splat(std.math.maxInt(u32));
                    for (result_rec.fields, 0..) |rf, wi| {
                        if (wi == inner_written) continue;
                        const left_wi = type_table.Table.writtenIndexOfName(left_rec.fields, rf.name) orelse continue;
                        const out_slot = result_rec.canonicalSlot(wi);
                        if (out_slot < 64) {
                            slot_map[out_slot] = @intCast(left_rec.canonicalSlot(left_wi));
                        }
                    }

                    var m = pred_mask;
                    while (m != 0) {
                        const out_slot: usize = @ctz(m);
                        m &= m - 1;
                        if (slot_map[out_slot] == std.math.maxInt(u32)) return node_id;
                    }

                    const remapped_fn = try cloneAndRemapRowFields(program, f.predicate.func_index, &slot_map, j.left_row);
                    f.predicate.func_index = remapped_fn;
                    f.input = j.left;
                    j.left = try pushdownFilters(program, pid, node_id, types, changed);
                    changed.* = true;
                    return child_id;
                },
                else => return node_id,
            }
        },
    }
}

/// Clones row function `src_fi` into a new child function in `program`, remapping every
/// `get_field` on `arg 0` (`$row`) via `slot_map` and updating `arg 0`'s type to `new_row_ty`.
fn cloneAndRemapRowFields(
    program: *ssa.Program,
    src_fi: u32,
    slot_map: *const [64]u32,
    new_row_ty: type_table.TypeId,
) !u32 {
    const a = program.allocator;
    const new_fi = try program.addChildFunction();
    const src = &program.functions.items[src_fi];
    const dst = &program.functions.items[new_fi];

    dst.effects = src.effects;
    dst.block_starts.clearRetainingCapacity();
    try dst.block_starts.appendSlice(a, src.block_starts.items);
    try dst.codes.appendSlice(a, src.codes.items);
    try dst.types.appendSlice(a, src.types.items);
    try dst.origins.appendSlice(a, src.origins.items);
    try dst.extra.appendSlice(a, src.extra.items);

    if (dst.types.items.len > 0 and dst.codes.items[0].tag == .arg) {
        dst.types.items[0] = new_row_ty;
    }
    for (dst.codes.items) |*op| {
        if (op.tag == .get_field and op.a == 0) {
            const old_slot = op.access().index;
            std.debug.assert(old_slot < 64 and slot_map[old_slot] != std.math.maxInt(u32));
            op.data = slot_map[old_slot];
        }
    }
    return new_fi;
}

// Column pruning (top-down `needed_cols` propagation)

inline fn combineMasks(a: ?ColMask, b: ?ColMask) ?ColMask {
    const am = a orelse return null;
    const bm = b orelse return null;
    return am | bm;
}

fn propagateNeededCols(
    program: *const ssa.Program,
    p: *Plan,
    types: *const type_table.Table,
    node_id: NodeId,
    needed: ?ColMask,
) void {
    switch (p.nodes.items[node_id]) {
        .scan => |*s| {
            s.needed_cols = if (nodeClosedRow(p, node_id, types) != null) needed else null;
        },
        .filter => |f| {
            const pred_mask = rowExprColMask(program, f.predicate.func_index);
            propagateNeededCols(program, p, types, f.input, combineMasks(needed, pred_mask));
        },
        .map => |m| {
            const func_mask = rowExprColMask(program, m.func.func_index);
            propagateNeededCols(program, p, types, m.input, func_mask);
        },
        .project => |pr| {
            var child_needed: ?ColMask = 0;
            for (pr.cols.slice(p.project_cols.items)) |col| {
                switch (col.value) {
                    .pick => |in_slot| {
                        child_needed = if (in_slot < 64)
                            combineMasks(child_needed, plan_mod.colBit(in_slot))
                        else
                            null;
                    },
                    .expr => |e| {
                        child_needed = combineMasks(child_needed, rowExprColMask(program, e.func_index));
                    },
                }
            }
            propagateNeededCols(program, p, types, pr.input, child_needed);
        },
        .project_row => |pr| {
            // Whole-row closure consumes a materialized table of all input columns.
            propagateNeededCols(program, p, types, pr.input, null);
        },
        .sort => |*s| {
            s.needed_cols = if (nodeClosedRow(p, s.input, types) != null) needed else null;
            var child_needed = needed;
            for (s.keys.slice(p.sort_keys.items)) |k| {
                child_needed = combineMasks(child_needed, rowExprColMask(program, k.expr.func_index));
            }
            propagateNeededCols(program, p, types, s.input, child_needed);
        },
        .aggregate => |a| {
            const child_needed: ?ColMask = if (a.value) |e|
                rowExprColMask(program, e.func_index)
            else
                0;
            propagateNeededCols(program, p, types, a.input, child_needed);
        },
        .group => |g| {
            var child_needed: ?ColMask = 0;
            for (g.fields.slice(p.group_fields.items)) |field| switch (field) {
                .key => |e| child_needed = combineMasks(child_needed, rowExprColMask(program, e.func_index)),
                .aggregate => |ag| if (ag.value) |e| {
                    child_needed = combineMasks(child_needed, rowExprColMask(program, e.func_index));
                },
                .nest => child_needed = null,
            };
            propagateNeededCols(program, p, types, g.input, child_needed);
        },
        .running => |r| {
            var child_needed: ?ColMask = 0;
            const in_row = nodeClosedRow(p, r.input, types);
            const out_rec = types.recordType(r.row_ty);
            if (in_row == null or out_rec == null) {
                child_needed = null;
            } else {
                const fields = r.fields.slice(p.running_fields.items);
                for (fields, 0..) |field, wi| switch (field) {
                    .keep => {
                        if (wi < out_rec.?.fields.len) {
                            const name = out_rec.?.fields[wi].name;
                            if (type_table.Table.writtenIndexOfName(in_row.?.rec.fields, name)) |in_wi| {
                                const in_slot = in_row.?.rec.canonicalSlot(in_wi);
                                child_needed = if (in_slot < 64)
                                    combineMasks(child_needed, plan_mod.colBit(in_slot))
                                else
                                    null;
                            } else {
                                child_needed = null;
                            }
                        } else {
                            child_needed = null;
                        }
                    },
                    .aggregate => |ag| if (ag.value) |e| {
                        child_needed = combineMasks(child_needed, rowExprColMask(program, e.func_index));
                    },
                };
            }
            for (r.keys.slice(p.key_exprs.items)) |k| {
                child_needed = combineMasks(child_needed, rowExprColMask(program, k.expr.func_index));
            }
            propagateNeededCols(program, p, types, r.input, child_needed);
        },
        .distinct => |d| {
            propagateNeededCols(program, p, types, d.input, null);
        },
        .join => |*j| {
            j.needed_cols = needed;
            const result_rec = types.recordType(j.result_row);
            const left_rec = types.recordType(j.left_row);
            const right_rec = types.recordType(j.right_row);
            if (result_rec == null or left_rec == null or right_rec == null) {
                propagateNeededCols(program, p, types, j.left, null);
                propagateNeededCols(program, p, types, j.right, null);
                return;
            }

            var left_needed: ?ColMask = 0;
            var right_needed: ?ColMask = 0;
            for (j.keys.slice(p.join_keys.items)) |jk| {
                left_needed = if (jk.left_col < 64) combineMasks(left_needed, plan_mod.colBit(jk.left_col)) else null;
                right_needed = if (jk.right_col < 64) combineMasks(right_needed, plan_mod.colBit(jk.right_col)) else null;
            }

            const result_fields = result_rec.?.fields;
            const left_fields = left_rec.?.fields;
            const right_fields = right_rec.?.fields;
            const inner_written = if (j.lookup) result_fields.len else result_fields.len - 1;

            for (result_fields, 0..) |rf, wi| {
                const out_slot = result_rec.?.canonicalSlot(wi);
                if (!plan_mod.maskHasCol(needed, out_slot)) continue;
                if (wi == inner_written) {
                    const sub_rec = types.recordType(j.sub_row);
                    if (sub_rec == null) {
                        right_needed = null;
                    } else {
                        for (sub_rec.?.fields) |sf| {
                            if (type_table.Table.writtenIndexOfName(right_fields, sf.name)) |r_wi| {
                                const r_slot = right_rec.?.canonicalSlot(r_wi);
                                right_needed = if (r_slot < 64) combineMasks(right_needed, plan_mod.colBit(r_slot)) else null;
                            } else {
                                right_needed = null;
                            }
                        }
                    }
                } else if (j.lookup and type_table.Table.writtenIndexOfName(left_fields, rf.name) == null) {
                    if (type_table.Table.writtenIndexOfName(right_fields, rf.name)) |r_wi| {
                        const r_slot = right_rec.?.canonicalSlot(r_wi);
                        right_needed = if (r_slot < 64) combineMasks(right_needed, plan_mod.colBit(r_slot)) else null;
                    } else {
                        right_needed = null;
                    }
                } else {
                    if (type_table.Table.writtenIndexOfName(left_fields, rf.name)) |l_wi| {
                        const l_slot = left_rec.?.canonicalSlot(l_wi);
                        left_needed = if (l_slot < 64) combineMasks(left_needed, plan_mod.colBit(l_slot)) else null;
                    } else {
                        left_needed = null;
                    }
                }
            }

            propagateNeededCols(program, p, types, j.left, left_needed);
            propagateNeededCols(program, p, types, j.right, right_needed);
        },
    }
}
