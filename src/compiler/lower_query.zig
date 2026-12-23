//! Query, row-expression, chart, reshape, and join lowering (`Builder` methods).
//!
//! Relational verbs (`filter`, `map`, `select`, `extend`, `sort`, `aggregate`, `group`, `running`,
//! `distinct`, `embed`, `lookup`) lower into typed `plan.Plan` trees executed via `exec_plan`.
//! `plan_opt` fuses contiguous single-use plans and applies logical rewrites before `plan_lower`
//! lowers every `exec_plan` into physical `col_*` SSA ops.

const std = @import("std");
const lower = @import("lower.zig");
const chart_mod = @import("chart.zig");
const sym = @import("../base/symbol.zig");
const obj_mod = @import("../runtime/object.zig");
const plan_mod = @import("../ir/plan.zig");
const ssa = @import("../ir/ssa.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");
const source_mod = @import("../base/source.zig");

const Atom = source_mod.Atom;
const Builder = lower.Builder;
const Error = lower.Error;
const ClosureParam = Builder.ClosureParam;

/// Accumulates one `plan.Plan` and its enclosing SSA input operands, emitting a single
/// `exec_plan` op on `finish`.
pub const PlanBuilder = struct {
    allocator: std.mem.Allocator,
    plan: plan_mod.Plan = .{},
    inputs: std.ArrayList(ssa.ValueId) = .empty,

    pub fn init(allocator: std.mem.Allocator) PlanBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PlanBuilder) void {
        self.plan.deinit(self.allocator);
        self.inputs.deinit(self.allocator);
    }

    pub fn addInput(self: *PlanBuilder, val: ssa.ValueId) Error!plan_mod.InputSlot {
        for (self.inputs.items, 0..) |existing, i| {
            if (existing == val) return @intCast(i);
        }
        const slot: plan_mod.InputSlot = @intCast(self.inputs.items.len);
        try self.inputs.append(self.allocator, val);
        return slot;
    }

    pub fn addScan(self: *PlanBuilder, table: ssa.ValueId, table_ty: typed.TypeId, origin: Atom) Error!plan_mod.NodeId {
        const slot = try self.addInput(table);
        return self.plan.addNode(self.allocator, .{
            .scan = .{
                .input = slot,
                .table_ty = table_ty,
            },
        }, origin);
    }

    /// Lowers a query row body as a hoisted child SSA function and registers its captures as
    /// plan inputs. Hoisted reads finish in the enclosing function before `exec_plan` is emitted.
    pub fn addRowExpr(
        self: *PlanBuilder,
        b: *Builder,
        params: []const ClosureParam,
        body_node: typed.NodeId,
        origin: Atom,
    ) Error!plan_mod.RowExpr {
        const RowBody = struct {
            node_id: typed.NodeId,

            pub fn emit(ctx: @This(), builder: *Builder, _: []const ssa.ValueId) Error!?ssa.ValueId {
                return builder.lowerTail(ctx.node_id);
            }
        };
        const parts = try b.lowerClosureParts(.{
            .params = params,
            .hoist_rows = true,
            .origin = origin,
        }, &.{body_node}, RowBody{ .node_id = body_node });
        defer b.allocator.free(parts.captures);

        var cap_slots = try std.ArrayList(plan_mod.InputSlot).initCapacity(self.allocator, parts.captures.len);
        defer cap_slots.deinit(self.allocator);
        for (parts.captures) |cap_val| {
            cap_slots.appendAssumeCapacity(try self.addInput(cap_val));
        }
        const range = try self.plan.addCaptures(self.allocator, cap_slots.items);
        return .{
            .func_index = parts.func_index,
            .captures = range,
        };
    }

    pub fn finish(
        self: *PlanBuilder,
        b: *Builder,
        root: plan_mod.NodeId,
        result_ty: typed.TypeId,
        origin: Atom,
    ) Error!ssa.ValueId {
        self.plan.root = root;
        self.plan.input_count = @intCast(self.inputs.items.len);
        const plan_id = try b.program.addPlan(self.plan);
        // Ownership transferred to `b.program.plans`.
        self.plan = .{};
        const extra_start = try b.addExtra(self.inputs.items);
        return b.program.addOp(b.current_function, .{
            .tag = .exec_plan,
            .a = plan_id,
            .b = extra_start,
            .c = @intCast(self.inputs.items.len),
            .data = @backingInt(result_ty),
        }, origin, result_ty);
    }
};

pub fn lowerQuery(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const items = self.typed_tree.extra.slice(node.range());
    const table = try self.lowerNode(items[0]);
    const verb: sym.Symbol = @fromBackingInt(node.c);
    if (verb == .board or verb == .calendar) {
        const input_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(items[0]).ty));
        const tid = try self.emitConst(@backingInt(input_ty), origin);
        const col_name = self.types.name(self.typed_tree.node(items[1]).fieldName().name);
        const col_str = try self.emitConstString(col_name, origin);
        const native_name = if (verb == .board) "__board_view" else "__calendar_view";
        return self.emitNativeTyped(native_name, &.{ table, tid, col_str }, origin, .view);
    }
    if (verb == .table and items.len == 1) {
        const input_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(items[0]).ty));
        const tid = try self.emitConst(@backingInt(input_ty), origin);
        return self.emitNativeTyped("__table_view", &.{ table, tid }, origin, .view);
    }
    if (chart_mod.isChartVerb(verb)) return chart_mod.lowerChart(self, table, items, node_id, verb);
    if (verb == .reshape) return self.lowerReshape(table, items, node_id);
    if (verb == .flatten) {
        return self.lowerFlatten(table, try self.substTy(self.typed_tree.node(items[0]).ty), node_id);
    }
    if (verb == .embed or verb == .lookup) return self.lowerEmbed(table, items, node_id, verb == .lookup);

    const input_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(items[0]).ty));
    if ((verb == .select or verb == .extend) and self.types.get(input_ty) == .record) {
        const guard = lower.LocalScopeGuard.begin(self);
        defer guard.end(self);
        try self.locals.append(self.allocator, .{
            .symbol = sym.Symbol.@"$row".value(),
            .value = table,
            .function = self.current_function,
        });
        return self.lowerNode(items[1]);
    }
    if (verb == .reverse) {
        return self.program.addOp(self.current_function, .{
            .tag = .reverse,
            .a = table,
            .data = @backingInt(try self.substTy(node.ty)),
        }, origin, try self.ssaTypeFor(node.ty));
    }
    if (verb == .distinct and self.types.get(input_ty) == .list) {
        const elem = self.types.get(input_ty).list;
        const dt = type_abi.dataTypeFor(self.types, elem) orelse return self.unsupported(.field_storage_unsupported, origin);
        if (dt == .record) return self.unsupported(.field_storage_unsupported, origin);
        return self.program.addOp(self.current_function, .{
            .tag = .distinct,
            .a = table,
            .data = @backingInt(try self.substTy(node.ty)),
        }, origin, try self.ssaTypeFor(node.ty));
    }
    if (verb == .distinct) {
        const validated = try self.validatedClosedTableRow(input_ty, origin);
        for (validated.fields) |field| {
            const dt = type_abi.dataTypeFor(self.types, field.ty) orelse return self.unsupported(.field_storage_unsupported, origin);
            if (dt == .record) return self.unsupported(.field_storage_unsupported, origin);
        }
    }

    // Over a list, the row is the bare element; over a table, it is the table's row record.
    const row_ty: typed.TypeId = switch (self.types.get(input_ty)) {
        .list => |elem| try self.ssaTypeFor(elem),
        .table => |row| try self.ssaTypeFor(row),
        else => return self.unsupported(.unsupported_query, origin),
    };

    if (verb == .map) {
        // A mapped element must have a storage form: `map (fn x -> ...)` builds a list of closures,
        // which no kernel or whole-row fallback can hold, so diagnose it upfront.
        const elem_ty = switch (self.types.get(self.types.unfolded(try self.substTy(node.ty)))) {
            .list => |elem| elem,
            else => return error.Unsupported,
        };
        if (type_abi.dataTypeFor(self.types, elem_ty) == null) return self.unsupported(.map_element_unsupported, origin);
    }

    if (verb == .sort) return self.lowerSort(table, input_ty, items[1..], origin, row_ty);
    if (verb == .@"drop-null") return lowerDropNull(self, table, input_ty, items[1..], node.ty, origin, row_ty);
    if (verb == .aggregate) return self.lowerAggregate(table, input_ty, items[1], row_ty);
    if (verb == .group) return self.lowerGroupVerb(table, input_ty, items[1], node.ty, row_ty);
    if (verb == .running) return self.lowerRunningVerb(table, input_ty, items[1], items[2..], node.ty, row_ty);

    const result_ty = try self.ssaTypeFor(node.ty);
    if (verb == .distinct) {
        var pb = PlanBuilder.init(self.allocator);
        defer pb.deinit();
        const scan = try pb.addScan(table, input_ty, origin);
        const root = try pb.plan.addNode(self.allocator, .{
            .distinct = .{
                .input = scan,
                .result_ty = result_ty,
            },
        }, origin);
        return pb.finish(self, root, result_ty, origin);
    }
    if (verb == .table) {
        const proj_row_ty = try self.substTy(self.typed_tree.node(items[1]).ty);
        const proj_table_ty = try self.types.intern(.{ .table = proj_row_ty });
        const projected = try lowerProject(self, table, items[1], input_ty, row_ty, proj_table_ty, origin);
        const tid = try self.emitConst(@backingInt(proj_table_ty), origin);
        return self.emitNativeTyped("__table_view", &.{ projected, tid }, origin, .view);
    }
    if (verb == .select or verb == .extend) {
        return lowerProject(self, table, items[1], input_ty, row_ty, result_ty, origin);
    }

    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };
    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);
    const expr = try pb.addRowExpr(self, &.{row_param}, items[1], origin);
    const root = switch (verb) {
        .filter => try pb.plan.addNode(self.allocator, .{
            .filter = .{
                .input = scan,
                .predicate = expr,
            },
        }, origin),
        .map => try pb.plan.addNode(self.allocator, .{
            .map = .{
                .input = scan,
                .func = expr,
                .result_ty = result_ty,
            },
        }, origin),
        else => return error.Unsupported,
    };
    return pb.finish(self, root, result_ty, origin);
}

const ProjBinding = struct {
    symbol: u32,
    expr: typed.NodeId,
    ty: typed.TypeId,
    eval_idx: u32 = 0,
    claimed: bool = false,
};

const PeeledField = struct {
    value_expr: typed.NodeId = typed.missing_node,
    /// Presentation nodes in innermost-first order (merge order).
    presentations: std.ArrayList(typed.NodeId) = .empty,

    fn deinit(self: *PeeledField, allocator: std.mem.Allocator) void {
        self.presentations.deinit(allocator);
    }
};

fn peelDecorators(
    tree: *const typed.Tree,
    allocator: std.mem.Allocator,
    start_id: typed.NodeId,
    pres_outer_first: *std.ArrayList(typed.NodeId),
) !typed.NodeId {
    var cur = start_id;
    while (cur != typed.missing_node) {
        const node = tree.node(cur);
        if (node.tag == .column_presentation) {
            try pres_outer_first.append(allocator, cur);
            cur = node.a;
        } else break;
    }
    return cur;
}

/// Peels top-level column presentation decorators off a projection field node.
fn peelProjectionField(
    tree: *const typed.Tree,
    allocator: std.mem.Allocator,
    field_id: typed.NodeId,
    bound_expr: typed.NodeId,
) !PeeledField {
    var out: PeeledField = .{};
    errdefer out.deinit(allocator);

    var outer_pres: std.ArrayList(typed.NodeId) = .empty;
    defer outer_pres.deinit(allocator);
    var core = try peelDecorators(tree, allocator, field_id, &outer_pres);
    if (bound_expr != typed.missing_node) {
        core = try peelDecorators(tree, allocator, bound_expr, &outer_pres);
    }
    out.value_expr = core;

    var i = outer_pres.items.len;
    while (i > 0) {
        i -= 1;
        try out.presentations.append(allocator, outer_pres.items[i]);
    }
    return out;
}

/// Collects earlier projection bindings (`available_bindings`) referenced free by `nodes`,
/// reusing `Builder.scanFree` instead of duplicating an AST walker.
fn collectProjDeps(
    self: *Builder,
    nodes: []const typed.NodeId,
    available_bindings: []const ProjBinding,
    bound_scratch: *std.ArrayList(u32),
    free_scratch: *std.ArrayList(u32),
    out_deps: *std.ArrayList(u32),
) Error!void {
    if (available_bindings.len == 0) return;
    const scope = lower.LocalScopeGuard.begin(self);
    defer scope.end(self);
    for (available_bindings) |b_item| {
        try self.locals.append(self.allocator, .{
            .symbol = b_item.symbol,
            .value = 0,
            .function = self.current_function,
        });
    }
    bound_scratch.clearRetainingCapacity();
    free_scratch.clearRetainingCapacity();
    for (nodes) |node_id| {
        if (node_id != typed.missing_node) try self.scanFree(node_id, bound_scratch, free_scratch, null);
    }
    for (free_scratch.items) |sym_id| {
        var bi = available_bindings.len;
        while (bi > 0) {
            bi -= 1;
            if (available_bindings[bi].symbol == sym_id) {
                const eval_idx = available_bindings[bi].eval_idx;
                var seen = false;
                for (out_deps.items) |existing| {
                    if (existing == eval_idx) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) try out_deps.append(self.allocator, eval_idx);
                break;
            }
        }
    }
}

/// If `expr_id` is a plain `load_field($row, col)` against a closed input row record,
/// returns the input table's canonical column slot.
fn directRowPickSlot(self: *Builder, expr_id: typed.NodeId, input_ty: typed.TypeId) Error!?u32 {
    if (expr_id == typed.missing_node) return null;
    const node = self.typed_tree.node(expr_id);
    if (node.tag != .load_field) return null;
    const access = node.access();
    const recv = self.typed_tree.node(access.receiver);
    if (recv.tag != .name_ref) return null;
    const ref = recv.nameRef();
    if (ref.value != typed.missing_node or ref.symbol != sym.Symbol.@"$row".value()) return null;
    const tbl = self.types.unfolded(input_ty);
    if (self.types.get(tbl) != .table) return null;
    const row = self.types.unfolded(self.types.get(tbl).table);
    const rec = switch (self.types.get(row)) {
        .record => |r| r,
        else => return null,
    };
    if (rec.tail != .none) return null;
    return try self.canonicalFieldPosition(rec.fields, access.index);
}

const ProjFieldEntry = struct {
    written_idx: usize,
    out_slot: u16,
    binding_idx: ?usize,
};

const DecomposedProject = struct {
    field_ids: []const typed.NodeId,
    bindings: std.ArrayList(ProjBinding),
    eval_order: std.ArrayList(ProjFieldEntry),

    fn deinit(self: *DecomposedProject, allocator: std.mem.Allocator) void {
        self.bindings.deinit(allocator);
        self.eval_order.deinit(allocator);
    }
};

/// Unpacks a `select`/`extend` body (a `record` or a `scope` of bindings ending in a `record`)
/// into topological column evaluation order: bound fields in binding order, then non-bound fields.
/// Returns null when the body is a dynamic record expression or has helper non-field bindings.
fn decomposeProjectionBody(
    self: *Builder,
    body_id: typed.NodeId,
    out_rec: type_table.RecordType,
) Error!?DecomposedProject {
    const body = self.typed_tree.node(body_id);
    var record_id: typed.NodeId = typed.missing_node;
    var bindings: std.ArrayList(ProjBinding) = .empty;
    errdefer bindings.deinit(self.allocator);

    if (body.tag == .record) {
        record_id = body_id;
    } else if (body.tag == .scope) {
        const scope_items = self.typed_tree.extras(body_id);
        if (scope_items.len > 0 and self.typed_tree.node(scope_items[scope_items.len - 1]).tag == .record) {
            var all_bindings = true;
            for (scope_items[0 .. scope_items.len - 1]) |item_id| {
                const item = self.typed_tree.node(item_id);
                if (item.tag != .binding) {
                    all_bindings = false;
                    break;
                }
                const bind = item.binding();
                try bindings.append(self.allocator, .{
                    .symbol = bind.symbol,
                    .expr = bind.value,
                    .ty = try self.ssaTypeFor(self.typed_tree.node(bind.value).ty),
                });
            }
            if (all_bindings) record_id = scope_items[scope_items.len - 1];
        }
    }
    if (record_id == typed.missing_node) {
        bindings.deinit(self.allocator);
        return null;
    }

    const field_ids = self.typed_tree.extra.slice(self.typed_tree.node(record_id).range());
    if (field_ids.len != out_rec.fields.len) {
        bindings.deinit(self.allocator);
        return null;
    }

    const field_entries = try self.allocator.alloc(ProjFieldEntry, field_ids.len);
    defer self.allocator.free(field_entries);

    var claimed_count: usize = 0;
    for (field_ids, 0..) |field_id, w_idx| {
        var cur = field_id;
        while (cur != typed.missing_node) {
            const n = self.typed_tree.node(cur);
            if (n.tag == .column_presentation) {
                cur = n.a;
            } else break;
        }
        var matched: ?usize = null;
        const core_node = self.typed_tree.node(cur);
        if (core_node.tag == .name_ref) {
            const ref = core_node.nameRef();
            if (ref.value == typed.missing_node) {
                for (bindings.items, 0..) |*b_item, bi| {
                    if (!b_item.claimed and b_item.symbol == ref.symbol) {
                        b_item.claimed = true;
                        claimed_count += 1;
                        matched = bi;
                        break;
                    }
                }
            }
        }
        field_entries[w_idx] = .{
            .written_idx = w_idx,
            .out_slot = @intCast(self.typed_tree.node(record_id).recordSlot(self.typed_tree, w_idx)),
            .binding_idx = matched,
        };
    }

    if (claimed_count != bindings.items.len) {
        bindings.deinit(self.allocator);
        return null;
    }

    var eval_order = try std.ArrayList(ProjFieldEntry).initCapacity(self.allocator, field_ids.len);
    errdefer eval_order.deinit(self.allocator);
    for (0..bindings.items.len) |bi| {
        for (field_entries) |entry| {
            if (entry.binding_idx == bi) {
                bindings.items[bi].eval_idx = @intCast(eval_order.items.len);
                eval_order.appendAssumeCapacity(entry);
                break;
            }
        }
    }
    for (field_entries) |entry| {
        if (entry.binding_idx == null) eval_order.appendAssumeCapacity(entry);
    }

    return .{ .field_ids = field_ids, .bindings = bindings, .eval_order = eval_order };
}

/// Lowers and merges peeled AST presentation programs (innermost-first) in the current function.
fn lowerPresentations(self: *Builder, pres_nodes: []const typed.NodeId, origin: Atom) Error!ssa.ValueId {
    var pres_val: ssa.ValueId = ssa.no_value;
    for (pres_nodes) |pres_node| {
        const prog = try self.lowerNode(self.typed_tree.node(pres_node).b);
        pres_val = if (pres_val == ssa.no_value)
            prog
        else
            try self.program.addOp(self.current_function, .{
                .tag = .merge_presentation,
                .a = pres_val,
                .b = prog,
            }, origin, ssa.opaque_object);
    }
    return pres_val;
}

/// Lowers `select` / `extend` into a structured per-column `project` plan node when the body is a
/// record (or a projection `scope` of bindings ending in a record), keeping value and presentation
/// lanes explicit through inlining, blending, and plan optimization. Falls back to `project_row`
/// for dynamic record-returning expressions (e.g. `select (make_row $)`).
fn lowerProject(
    self: *Builder,
    table: ssa.ValueId,
    body_id: typed.NodeId,
    input_ty: typed.TypeId,
    row_ty: typed.TypeId,
    result_ty: typed.TypeId,
    origin: Atom,
) Error!ssa.ValueId {
    if (self.types.get(input_ty) != .table) return self.unsupported(.unsupported_query, origin);
    const out_row_ty = self.types.tableRow(result_ty) orelse return self.unsupported(.unsupported_query, origin);
    const out_rec = self.types.recordType(out_row_ty) orelse return self.unsupported(.unsupported_query, origin);
    for (out_rec.fields) |field| {
        if (type_abi.dataTypeFor(self.types, field.ty) == null) {
            return self.unsupported(.field_storage_unsupported, origin);
        }
    }

    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };
    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);

    var decomposed = try decomposeProjectionBody(self, body_id, out_rec);
    if (decomposed == null) {
        const func = try pb.addRowExpr(self, &.{row_param}, body_id, origin);
        const root = try pb.plan.addNode(self.allocator, .{
            .project_row = .{
                .input = scan,
                .func = func,
                .result_ty = result_ty,
            },
        }, origin);
        return pb.finish(self, root, result_ty, origin);
    }
    defer decomposed.?.deinit(self.allocator);

    var cols = try std.ArrayList(plan_mod.ProjectCol).initCapacity(self.allocator, decomposed.?.eval_order.items.len);
    defer cols.deinit(self.allocator);

    var bound_scratch: std.ArrayList(u32) = .empty;
    defer bound_scratch.deinit(self.allocator);
    var free_scratch: std.ArrayList(u32) = .empty;
    defer free_scratch.deinit(self.allocator);
    var dep_nodes: std.ArrayList(typed.NodeId) = .empty;
    defer dep_nodes.deinit(self.allocator);
    var col_deps: std.ArrayList(u32) = .empty;
    defer col_deps.deinit(self.allocator);
    var params_buf: std.ArrayList(ClosureParam) = .empty;
    defer params_buf.deinit(self.allocator);

    for (decomposed.?.eval_order.items) |entry| {
        const field_id = decomposed.?.field_ids[entry.written_idx];
        const field_origin = self.typed_tree.nodeOrigin(field_id);
        const bound_expr = if (entry.binding_idx) |bi| decomposed.?.bindings.items[bi].expr else typed.missing_node;
        const available_bindings = if (entry.binding_idx) |bi| decomposed.?.bindings.items[0..bi] else decomposed.?.bindings.items;

        var peeled = try peelProjectionField(self.typed_tree, self.allocator, field_id, bound_expr);
        defer peeled.deinit(self.allocator);

        var pres_val = try lowerPresentations(self, peeled.presentations.items, field_origin);

        dep_nodes.clearRetainingCapacity();
        try dep_nodes.append(self.allocator, peeled.value_expr);
        col_deps.clearRetainingCapacity();
        try collectProjDeps(self, dep_nodes.items, available_bindings, &bound_scratch, &free_scratch, &col_deps);
        const deps_range = try pb.plan.addDeps(self.allocator, col_deps.items);

        params_buf.clearRetainingCapacity();
        try params_buf.append(self.allocator, row_param);
        for (col_deps.items) |dep_eval_idx| {
            const dep_binding = for (available_bindings) |b_item| {
                if (b_item.eval_idx == dep_eval_idx) break b_item;
            } else unreachable;
            try params_buf.append(self.allocator, .{ .symbol = dep_binding.symbol, .ty = dep_binding.ty });
        }

        var col_value: plan_mod.ProjectCol.Value = undefined;
        var is_pick = false;
        if (col_deps.items.len == 0) {
            if (try directRowPickSlot(self, peeled.value_expr, input_ty)) |slot| {
                col_value = .{ .pick = slot };
                is_pick = true;
            } else {
                col_value = .{ .expr = try pb.addRowExpr(self, params_buf.items, peeled.value_expr, field_origin) };
            }
        } else {
            col_value = .{ .expr = try pb.addRowExpr(self, params_buf.items, peeled.value_expr, field_origin) };
        }

        if (pres_val == ssa.no_value and !is_pick) {
            const static_prog = try self.resolveNodeScalarProgram(if (bound_expr != typed.missing_node) bound_expr else field_id);
            if (static_prog != 0) {
                pres_val = try self.program.addOp(self.current_function, .{ .tag = .const_str, .data = static_prog }, field_origin, ssa.opaque_object);
            }
        }

        const pres_slot: plan_mod.InputSlot = if (pres_val != ssa.no_value)
            try pb.addInput(pres_val)
        else
            plan_mod.no_input;

        cols.appendAssumeCapacity(.{
            .out_slot = entry.out_slot,
            .value = col_value,
            .deps = deps_range,
            .presentation = pres_slot,
        });
    }

    const cols_range = try pb.plan.addProjectCols(self.allocator, cols.items);
    const root = try pb.plan.addNode(self.allocator, .{
        .project = .{
            .input = scan,
            .cols = cols_range,
            .result_ty = result_ty,
        },
    }, origin);
    return pb.finish(self, root, result_ty, origin);
}

fn lowerDropNull(
    self: *Builder,
    table: ssa.ValueId,
    input_ty: typed.TypeId,
    col_specs: []const typed.NodeId,
    raw_result_ty: typed.TypeId,
    origin: Atom,
    row_ty: typed.TypeId,
) Error!ssa.ValueId {
    const result_ty = try self.ssaTypeFor(raw_result_ty);
    const empty_caps = plan_mod.Range(plan_mod.InputSlot){ .start = 0, .len = 0 };
    const empty_deps = plan_mod.Range(u32){ .start = 0, .len = 0 };

    // List form: `[T?] |> drop-null` filters out nulls and unboxes elements to `[T]`.
    if (self.types.get(input_ty) == .list) {
        const elem_ty = self.types.unfolded(self.types.get(input_ty).list);
        const inner_ty = switch (self.types.get(elem_ty)) {
            .optional => |inner| inner,
            else => return table,
        };
        const inner_ssa = try self.ssaTypeFor(inner_ty);

        var pb = PlanBuilder.init(self.allocator);
        defer pb.deinit();
        const scan = try pb.addScan(table, input_ty, origin);

        const pred_fn = try self.program.addChildFunction();
        const elem_arg = try self.program.addArg(pred_fn, row_ty);
        const zero = try self.program.addOp(pred_fn, .{ .tag = .const_val, .data = 0 }, origin, .int);
        const is_null = try self.program.addOp(pred_fn, .{ .tag = .eq, .a = elem_arg, .b = zero }, origin, .bool);
        const not_null = try self.program.addOp(pred_fn, .{ .tag = .not, .a = is_null }, origin, .bool);
        _ = try self.program.addOp(pred_fn, .{ .tag = .ret, .a = not_null }, origin, .void);
        self.program.functions.items[pred_fn].effects = .pure;

        const filtered = try pb.plan.addNode(self.allocator, .{
            .filter = .{
                .input = scan,
                .predicate = .{ .func_index = pred_fn, .captures = empty_caps },
            },
        }, origin);

        const unbox_fn = try self.program.addChildFunction();
        const map_arg = try self.program.addArg(unbox_fn, row_ty);
        const unboxed = try self.program.addOp(unbox_fn, .{ .tag = .unbox, .a = map_arg }, origin, inner_ssa);
        _ = try self.program.addOp(unbox_fn, .{ .tag = .ret, .a = unboxed }, origin, .void);
        self.program.functions.items[unbox_fn].effects = .{ .abort_traps = true };

        const mapped = try pb.plan.addNode(self.allocator, .{
            .map = .{
                .input = filtered,
                .func = .{ .func_index = unbox_fn, .captures = empty_caps },
                .result_ty = result_ty,
            },
        }, origin);
        return pb.finish(self, mapped, result_ty, origin);
    }

    // Table form: filter non-null on each optional target column, then project picks + unboxes.
    const in_validated = try self.validatedClosedTableRow(input_ty, origin);
    const in_rec = self.types.recordType(in_validated.row_ty) orelse return self.unsupported(.unsupported_query, origin);
    const out_row_ty = self.types.tableRow(result_ty) orelse return self.unsupported(.unsupported_query, origin);
    const out_rec = self.types.recordType(out_row_ty) orelse return self.unsupported(.unsupported_query, origin);

    const NarrowTarget = struct {
        in_slot: u32,
        in_ty: typed.TypeId,
        out_ty: typed.TypeId,
        spec_node: typed.NodeId,
    };
    var targets: std.ArrayList(NarrowTarget) = .empty;
    defer targets.deinit(self.allocator);

    for (col_specs) |spec_id| {
        const spec_node = self.typed_tree.node(spec_id);
        const field_name = spec_node.b;
        const wi = type_table.Table.writtenIndexOfName(in_validated.fields, field_name) orelse
            return self.unsupported(.unsupported_query, origin);
        const in_field = in_validated.fields[wi];
        const in_unfolded = self.types.unfolded(in_field.ty);
        const inner_ty = switch (self.types.get(in_unfolded)) {
            .optional => |inner| inner,
            else => continue,
        };
        const in_slot: u32 = @intCast(in_rec.canonicalSlot(wi));
        var dup = false;
        for (targets.items) |existing| {
            if (existing.in_slot == in_slot) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        try targets.append(self.allocator, .{
            .in_slot = in_slot,
            .in_ty = try self.ssaTypeFor(in_unfolded),
            .out_ty = try self.ssaTypeFor(inner_ty),
            .spec_node = spec_id,
        });
    }

    if (targets.items.len == 0) return table;

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);

    // Filter predicate: all targeted optional columns are non-null.
    const pred_fn = try self.program.addChildFunction();
    const pred_row = try self.program.addArg(pred_fn, row_ty);
    const zero = try self.program.addOp(pred_fn, .{ .tag = .const_val, .data = 0 }, origin, .int);
    const false_val = try self.program.addOp(pred_fn, .{ .tag = .const_val, .data = 0 }, origin, .bool);
    var combined: ssa.ValueId = ssa.no_value;
    for (targets.items) |target| {
        const field_val = try self.program.addOp(pred_fn, .{
            .tag = .get_field,
            .a = pred_row,
            .data = target.in_slot,
        }, origin, target.in_ty);
        const is_null = try self.program.addOp(pred_fn, .{ .tag = .eq, .a = field_val, .b = zero }, origin, .bool);
        const not_null = try self.program.addOp(pred_fn, .{ .tag = .not, .a = is_null }, origin, .bool);
        combined = if (combined == ssa.no_value)
            not_null
        else
            try self.program.addOp(pred_fn, .{ .tag = .select, .a = combined, .b = not_null, .c = false_val }, origin, .bool);
    }
    _ = try self.program.addOp(pred_fn, .{ .tag = .ret, .a = combined }, origin, .void);
    self.program.functions.items[pred_fn].effects = .pure;

    const filtered = try pb.plan.addNode(self.allocator, .{
        .filter = .{
            .input = scan,
            .predicate = .{ .func_index = pred_fn, .captures = empty_caps },
        },
    }, origin);

    // Project: unchanged columns stay direct picks; narrowed columns unbox and keep static format.
    var cols = try std.ArrayList(plan_mod.ProjectCol).initCapacity(self.allocator, out_rec.fields.len);
    defer cols.deinit(self.allocator);
    for (out_rec.fields, 0..) |out_field, out_wi| {
        const in_wi = type_table.Table.writtenIndexOfName(in_validated.fields, out_field.name) orelse
            return self.unsupported(.unsupported_query, origin);
        const in_slot: u32 = @intCast(in_rec.canonicalSlot(in_wi));
        const out_slot: u16 = @intCast(out_rec.canonicalSlot(out_wi));

        var narrowed: ?NarrowTarget = null;
        for (targets.items) |target| {
            if (target.in_slot == in_slot) {
                narrowed = target;
                break;
            }
        }

        if (narrowed) |target| {
            const unbox_fn = try self.program.addChildFunction();
            const row_arg = try self.program.addArg(unbox_fn, row_ty);
            const field_val = try self.program.addOp(unbox_fn, .{
                .tag = .get_field,
                .a = row_arg,
                .data = target.in_slot,
            }, origin, target.in_ty);
            const unboxed = try self.program.addOp(unbox_fn, .{
                .tag = .unbox,
                .a = field_val,
            }, origin, target.out_ty);
            _ = try self.program.addOp(unbox_fn, .{ .tag = .ret, .a = unboxed }, origin, .void);
            self.program.functions.items[unbox_fn].effects = .{ .abort_traps = true };

            var pres_slot = plan_mod.no_input;
            const static_prog = try self.resolveNodeScalarProgram(target.spec_node);
            if (static_prog != 0) {
                const pres_val = try self.program.addOp(self.current_function, .{
                    .tag = .const_str,
                    .data = static_prog,
                }, origin, ssa.opaque_object);
                pres_slot = try pb.addInput(pres_val);
            }
            cols.appendAssumeCapacity(.{
                .out_slot = out_slot,
                .value = .{ .expr = .{ .func_index = unbox_fn, .captures = empty_caps } },
                .deps = empty_deps,
                .presentation = pres_slot,
            });
        } else {
            cols.appendAssumeCapacity(.{
                .out_slot = out_slot,
                .value = .{ .pick = in_slot },
                .deps = empty_deps,
                .presentation = plan_mod.no_input,
            });
        }
    }

    const cols_range = try pb.plan.addProjectCols(self.allocator, cols.items);
    const projected = try pb.plan.addNode(self.allocator, .{
        .project = .{
            .input = filtered,
            .cols = cols_range,
            .result_ty = result_ty,
        },
    }, origin);
    return pb.finish(self, projected, result_ty, origin);
}

/// Whether calling `callee` with `args` may perform a non-trap effect that requires a fiber.
pub fn applyPerformsFiberEffect(self: *Builder, callee: typed.Node, args: []const typed.NodeId) Error!bool {
    if (try calleeEffects(self, callee)) |effects| {
        if (effectRowNeedsFiber(self, effects)) return true;
    }
    if (try calleeTakesFunction(self, callee)) {
        for (args) |arg_id| {
            const arg_node = self.typed_tree.node(arg_id);
            if (try calleeEffects(self, arg_node)) |arg_effects| {
                if (effectRowNeedsFiber(self, arg_effects)) return true;
            }
        }
    }
    return false;
}

fn calleeTakesFunction(self: *Builder, callee: typed.Node) Error!bool {
    const ty = self.types.unfolded(try self.substTy(callee.ty));
    const func = switch (self.types.get(ty)) {
        .func => |f| f,
        else => return false,
    };
    for (func.params) |param| {
        if (self.types.get(self.types.unfolded(param)) == .func) return true;
    }
    return false;
}

/// The effects a call performs. A function defined in the program performs what its own
/// definition's type says: the effect row instantiated at the call site is unified with
/// the enclosing query's, so a pure helper called over a host table would read as
/// performing the table's read there. Any other callee goes by its type at the call.
fn calleeEffects(self: *Builder, callee: typed.Node) Error!?typed.TypeId {
    if (callee.tag == .name_ref) {
        const ref = callee.nameRef();
        if (ref.value != typed.missing_node) {
            const def = self.typed_tree.node(ref.value);
            if (def.tag == .@"fn" or def.tag == .multi_fn) {
                switch (self.types.get(self.types.unfolded(def.ty))) {
                    .func => |func| return func.effects,
                    else => {},
                }
            }
        }
    }
    return switch (self.types.get(self.types.unfolded(try self.substTy(callee.ty)))) {
        .func => |func| func.effects,
        else => @as(?typed.TypeId, null),
    };
}

/// Whether a callee's effect row names a non-trap effect that only the fiber can service. A row
/// left as a variable names nothing, so it does not.
fn effectRowNeedsFiber(self: *const Builder, effects: typed.TypeId) bool {
    const rec = switch (self.types.get(effects)) {
        .record => |rec| rec,
        else => return false,
    };
    for (rec.fields) |field| {
        if (sym.isTrapEffectName(self.types.name(field.name))) continue;
        return true;
    }
    return false;
}

pub fn lowerReshape(self: *Builder, table: ssa.ValueId, items: []const typed.NodeId, node_id: typed.NodeId) Error!ssa.ValueId {
    const origin = self.typed_tree.nodeOrigin(node_id);
    const input_validated = try self.validatedClosedTableRow(try self.substTy(self.typed_tree.node(items[0]).ty), origin);
    const input_fields = input_validated.fields;

    var marker_index: ?usize = null;
    for (items[1..], 0..) |spec, i| {
        switch (self.typed_tree.node(spec).tag) {
            .reshape_spread, .reshape_unpivot => {
                if (marker_index != null) return self.unsupported(.reshape_shape_unsupported, origin);
                marker_index = i + 1;
            },
            else => {},
        }
    }
    const marker = marker_index orelse return self.unsupported(.reshape_shape_unsupported, origin);
    const marker_node = self.typed_tree.node(items[marker]);

    if (marker_node.tag == .reshape_spread) {
        if (marker + 2 != items.len) return self.unsupported(.reshape_shape_unsupported, origin);
        var keys: std.ArrayList(u32) = .empty;
        defer keys.deinit(self.allocator);
        for (items[1..marker]) |key| {
            const key_node = self.typed_tree.node(key);
            if (key_node.tag != .load_field) return self.unsupported(.reshape_shape_unsupported, origin);
            const key_dt = type_abi.dataTypeFor(self.types, try self.substTy(key_node.ty)) orelse return self.unsupported(.field_storage_unsupported, origin);
            if (key_dt == .record) return self.unsupported(.reshape_shape_unsupported, origin);
            try keys.append(self.allocator, try self.canonicalFieldPosition(input_fields, key_node.fieldName().name));
        }
        const axis_node = self.typed_tree.node(marker_node.unary());
        if (axis_node.tag != .load_field) return self.unsupported(.reshape_shape_unsupported, origin);
        const axis_dt = type_abi.dataTypeFor(self.types, try self.substTy(axis_node.ty)) orelse return self.unsupported(.field_storage_unsupported, origin);
        if (axis_dt == .record or axis_dt == .variant) return self.unsupported(.reshape_shape_unsupported, origin);
        const axis = try self.canonicalFieldPosition(input_fields, axis_node.fieldName().name);

        const agg = self.typed_tree.node(items[marker + 1]);
        if (agg.tag != .aggregate or agg.unary() == typed.missing_node) return self.unsupported(.reshape_shape_unsupported, origin);
        const operand = self.typed_tree.node(agg.unary());
        if (operand.tag != .load_field) return self.unsupported(.reshape_shape_unsupported, origin);
        const value = try self.canonicalFieldPosition(input_fields, operand.fieldName().name);
        const dt = type_abi.dataTypeFor(self.types, try self.substTy(self.typed_tree.node(agg.unary()).ty)) orelse return self.unsupported(.field_storage_unsupported, origin);
        const extra = try self.addExtra(keys.items);
        const meta: ssa.PivotMeta = .{
            .axis = @intCast(axis),
            .value = @intCast(value),
            .reducer = @fromBackingInt(@as(u8, @intCast(agg.c))),
            .dt = dt,
        };
        return self.program.addOp(self.current_function, .{
            .tag = .reshape_pivot,
            .a = table,
            .b = extra,
            .c = @intCast(keys.items.len),
            .data = meta.bits(),
        }, origin, try self.ssaTypeFor(self.typed_tree.node(node_id).ty));
    }

    if (marker_node.tag == .reshape_unpivot) {
        if (marker + 1 != items.len) return self.unsupported(.reshape_shape_unsupported, origin);
        var indexes: std.ArrayList(u32) = .empty;
        defer indexes.deinit(self.allocator);
        for (items[1..marker]) |key| {
            const key_node = self.typed_tree.node(key);
            if (key_node.tag != .load_field) return self.unsupported(.reshape_shape_unsupported, origin);
            try indexes.append(self.allocator, try self.canonicalFieldPosition(input_fields, key_node.fieldName().name));
        }
        const key_count = indexes.items.len;
        const unp = marker_node.reshapeUnpivot(self.typed_tree);
        for (unp.columns) |col| {
            const col_node = self.typed_tree.node(col);
            if (col_node.tag != .load_field) return self.unsupported(.reshape_shape_unsupported, origin);
            try indexes.append(self.allocator, try self.canonicalFieldPosition(input_fields, col_node.fieldName().name));
        }
        const result_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(node_id).ty));
        _ = try self.validatedClosedTableRow(result_ty, origin);
        const extra = try self.addExtra(indexes.items);
        const meta: ssa.UnpivotMeta = .{
            .key_count = @intCast(key_count),
            .source_count = @intCast(unp.columns.len),
            .result_ty = result_ty,
        };
        return self.program.addOp(self.current_function, .{
            .tag = .reshape_unpivot,
            .a = table,
            .b = extra,
            .c = @intCast(indexes.items.len),
            .data = meta.bits(),
        }, origin, result_ty);
    }
    return self.unsupported(.reshape_shape_unsupported, origin);
}

pub fn lowerSort(
    self: *Builder,
    table: ssa.ValueId,
    input_ty: typed.TypeId,
    keys: []const typed.NodeId,
    origin: Atom,
    row_ty: typed.TypeId,
) Error!ssa.ValueId {
    if (keys.len > 64) return self.unsupported(.unsupported_query, origin);

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);
    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };

    var sort_keys = try std.ArrayList(plan_mod.SortKey).initCapacity(self.allocator, keys.len);
    defer sort_keys.deinit(self.allocator);

    for (keys) |key_id| {
        const key_node = self.typed_tree.node(key_id);
        const descending = key_node.tag == .neg;
        const key_expr = if (descending) key_node.unary() else key_id;
        const key_ty = try self.substTy(self.typed_tree.node(key_expr).ty);
        const key_dt = type_abi.dataTypeFor(self.types, key_ty) orelse
            return self.unsupported(.field_storage_unsupported, self.typed_tree.nodeOrigin(key_expr));
        if (key_dt == .record) return self.unsupported(.field_storage_unsupported, self.typed_tree.nodeOrigin(key_expr));
        sort_keys.appendAssumeCapacity(.{
            .expr = try pb.addRowExpr(self, &.{row_param}, key_expr, origin),
            .dt = key_dt,
            .descending = descending,
        });
    }

    const keys_range = try pb.plan.addSortKeys(self.allocator, sort_keys.items);
    const root = try pb.plan.addNode(self.allocator, .{
        .sort = .{
            .input = scan,
            .keys = keys_range,
        },
    }, origin);
    return pb.finish(self, root, input_ty, origin);
}

pub fn lowerAggregate(
    self: *Builder,
    table: ssa.ValueId,
    input_ty: typed.TypeId,
    agg_id: typed.NodeId,
    row_ty: typed.TypeId,
) Error!ssa.ValueId {
    const agg = self.typed_tree.node(agg_id);
    const origin = self.typed_tree.nodeOrigin(agg_id);
    const result_ty = try self.ssaTypeFor(agg.ty);
    const dt: obj_mod.DataType = if (agg.a == typed.missing_node)
        .int64
    else
        type_abi.dataTypeFor(self.types, try self.substTy(self.typed_tree.node(agg.a).ty)) orelse
            return self.unsupported(.field_storage_unsupported, origin);

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);
    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };
    const value_expr: ?plan_mod.RowExpr = if (agg.a == typed.missing_node)
        null
    else
        try pb.addRowExpr(self, &.{row_param}, agg.a, origin);
    const root = try pb.plan.addNode(self.allocator, .{
        .aggregate = .{
            .input = scan,
            .value = value_expr,
            .reducer = @fromBackingInt(@as(u8, @intCast(agg.c))),
            .dt = dt,
            .result_ty = result_ty,
        },
    }, origin);
    return pb.finish(self, root, result_ty, origin);
}

fn aggregateOperandDt(self: *Builder, field: typed.Node) Error!obj_mod.DataType {
    if (field.a == typed.missing_node) return .int64;
    const op_ty = try self.substTy(self.typed_tree.node(field.a).ty);
    return type_abi.dataTypeFor(self.types, op_ty) orelse
        self.unsupported(.field_storage_unsupported, self.typed_tree.nodeOrigin(field.a));
}

fn keyOperandDt(self: *Builder, key_id: typed.NodeId) Error!obj_mod.DataType {
    const key_ty = try self.substTy(self.typed_tree.node(key_id).ty);
    const key_dt = type_abi.dataTypeFor(self.types, key_ty) orelse
        return self.unsupported(.field_storage_unsupported, self.typed_tree.nodeOrigin(key_id));
    if (key_dt == .record) return self.unsupported(.field_storage_unsupported, self.typed_tree.nodeOrigin(key_id));
    return key_dt;
}

pub fn lowerGroupVerb(
    self: *Builder,
    table: ssa.ValueId,
    input_ty: typed.TypeId,
    record_id: typed.NodeId,
    result_table_ty: typed.TypeId,
    row_ty: typed.TypeId,
) Error!ssa.ValueId {
    const origin = self.typed_tree.nodeOrigin(record_id);
    const rec_node = self.typed_tree.node(record_id);
    const validated = try self.validatedClosedTableRow(try self.substTy(result_table_ty), origin);
    const field_ids = self.typed_tree.extra.slice(rec_node.range());

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);
    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };

    var fields = try std.ArrayList(plan_mod.GroupField).initCapacity(self.allocator, field_ids.len);
    defer fields.deinit(self.allocator);
    var key_count: usize = 0;
    for (field_ids) |field_id| {
        const field = self.typed_tree.node(field_id);
        switch (field.tag) {
            .nest => fields.appendAssumeCapacity(.nest),
            .aggregate => {
                const dt = try aggregateOperandDt(self, field);
                const val: ?plan_mod.RowExpr = if (field.a == typed.missing_node)
                    null
                else
                    try pb.addRowExpr(self, &.{row_param}, field.a, origin);
                fields.appendAssumeCapacity(.{
                    .aggregate = .{
                        .value = val,
                        .reducer = @fromBackingInt(@as(u8, @intCast(field.c))),
                        .dt = dt,
                    },
                });
            },
            else => {
                _ = try keyOperandDt(self, field_id);
                key_count += 1;
                fields.appendAssumeCapacity(.{
                    .key = try pb.addRowExpr(self, &.{row_param}, field_id, origin),
                });
            },
        }
    }
    if (key_count == 0) return self.unsupported(.unsupported_query, origin);

    const fields_range = try pb.plan.addGroupFields(self.allocator, fields.items);
    const result_ty = try self.types.intern(.{ .table = validated.row_ty });
    const root = try pb.plan.addNode(self.allocator, .{
        .group = .{
            .input = scan,
            .fields = fields_range,
            .row_ty = validated.row_ty,
        },
    }, origin);
    return pb.finish(self, root, result_ty, origin);
}

pub fn lowerRunningVerb(
    self: *Builder,
    table: ssa.ValueId,
    input_ty: typed.TypeId,
    record_id: typed.NodeId,
    key_ids: []const typed.NodeId,
    result_table_ty: typed.TypeId,
    row_ty: typed.TypeId,
) Error!ssa.ValueId {
    const origin = self.typed_tree.nodeOrigin(record_id);
    _ = try self.validatedClosedTableRow(input_ty, origin);
    const rec_node = self.typed_tree.node(record_id);
    const validated = try self.validatedClosedTableRow(try self.substTy(result_table_ty), origin);
    const field_ids = self.typed_tree.extra.slice(rec_node.range());

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, input_ty, origin);
    const row_param: ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };

    var fields = try std.ArrayList(plan_mod.RunningField).initCapacity(self.allocator, field_ids.len);
    defer fields.deinit(self.allocator);
    for (field_ids) |field_id| {
        const field = self.typed_tree.node(field_id);
        if (field.tag == .aggregate) {
            const dt = try aggregateOperandDt(self, field);
            const val: ?plan_mod.RowExpr = if (field.a == typed.missing_node)
                null
            else
                try pb.addRowExpr(self, &.{row_param}, field.a, origin);
            fields.appendAssumeCapacity(.{
                .aggregate = .{
                    .value = val,
                    .reducer = @fromBackingInt(@as(u8, @intCast(field.c))),
                    .dt = dt,
                    .offset = @intCast(field.b & 0xFF),
                },
            });
        } else {
            fields.appendAssumeCapacity(.keep);
        }
    }

    var keys = try std.ArrayList(plan_mod.KeyExpr).initCapacity(self.allocator, key_ids.len);
    defer keys.deinit(self.allocator);
    for (key_ids) |key_id| {
        const dt = try keyOperandDt(self, key_id);
        keys.appendAssumeCapacity(.{
            .expr = try pb.addRowExpr(self, &.{row_param}, key_id, origin),
            .dt = dt,
        });
    }

    const fields_range = try pb.plan.addRunningFields(self.allocator, fields.items);
    const keys_range = try pb.plan.addKeyExprs(self.allocator, keys.items);
    const result_ty = try self.types.intern(.{ .table = validated.row_ty });
    const root = try pb.plan.addNode(self.allocator, .{
        .running = .{
            .input = scan,
            .fields = fields_range,
            .keys = keys_range,
            .row_ty = validated.row_ty,
        },
    }, origin);
    return pb.finish(self, root, result_ty, origin);
}

/// flatten lowers to a direct flatten op: the input table value, the nested column's
/// canonical index, and the result-row TypeId for the output schema.
pub fn lowerFlatten(self: *Builder, input: ssa.ValueId, in_table_ty: typed.TypeId, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    if (self.types.get(self.types.unfolded(in_table_ty)) == .list) {
        const seed = try self.emptySequence(try self.substTy(node.ty), origin);
        return self.emitNative("__concat_all", &.{ input, seed }, origin);
    }
    const in_validated = try self.validatedClosedTableRow(in_table_ty, origin);
    const in_fields = in_validated.fields;
    var nested_canon: ?u32 = null;
    for (in_fields, 0..) |field, wi| {
        if (self.types.get(self.types.unfolded(field.ty)) == .table) {
            nested_canon = @intCast(self.types.canonicalIndex(in_fields, wi));
        }
    }
    const nested = nested_canon orelse return self.unsupported(.unsupported_query, origin);

    const result_validated = try self.validatedClosedTableRow(try self.substTy(node.ty), origin);
    return self.program.addOp(self.current_function, .{
        .tag = .flatten,
        .a = input,
        .b = nested,
        .data = @backingInt(result_validated.row_ty),
    }, origin, try self.ssaTypeFor(node.ty));
}

/// `embed` / `lookup` lower directly into a `Plan` `join` node over two `scan`s so plan fusion,
/// predicate pushdown, and column pruning optimize across joins before `plan_lower` lowers them.
pub fn lowerEmbed(self: *Builder, t1: ssa.ValueId, items: []const typed.NodeId, node_id: typed.NodeId, lookup: bool) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const t2 = try self.lowerNode(items[1]);
    const t1_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(items[0]).ty));
    const t2_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(items[1]).ty));
    const t1_validated = try self.validatedClosedTableRow(t1_ty, origin);
    const t2_validated = try self.validatedClosedTableRow(t2_ty, origin);
    const t1_row = t1_validated.row_ty;
    const t2_row = t2_validated.row_ty;
    const t1_fields = t1_validated.fields;
    const t2_fields = t2_validated.fields;

    const key_count = items.len - 2;
    var join_keys = try std.ArrayList(plan_mod.JoinKey).initCapacity(self.allocator, key_count);
    defer join_keys.deinit(self.allocator);
    for (items[2..]) |marker_id| {
        const marker = self.typed_tree.node(marker_id);
        if (marker.tag != .join_key) return error.Unsupported;
        const jk = marker.joinKey();
        const t1_written = type_table.Table.writtenIndexOfName(t1_fields, jk.left) orelse
            return self.unsupported(.embed_key_unsupported, origin);
        const t2_written = type_table.Table.writtenIndexOfName(t2_fields, jk.right) orelse
            return self.unsupported(.embed_key_unsupported, origin);
        const key_dt = type_abi.dataTypeFor(self.types, t1_fields[t1_written].ty) orelse
            return self.unsupported(.embed_key_unsupported, origin);
        if (key_dt == .record) return self.unsupported(.embed_key_unsupported, origin);
        join_keys.appendAssumeCapacity(.{
            .left_col = @intCast(self.types.canonicalIndex(t1_fields, t1_written)),
            .right_col = @intCast(self.types.canonicalIndex(t2_fields, t2_written)),
        });
    }

    const result_validated = try self.validatedClosedTableRow(try self.substTy(node.ty), origin);
    const result_row = result_validated.row_ty;
    const result_fields = result_validated.fields;
    const sub_row: typed.TypeId = if (lookup) .none else self.types.tableRow(result_fields[result_fields.len - 1].ty) orelse return error.Unsupported;

    var pb = PlanBuilder.init(self.allocator);
    defer pb.deinit();
    const left = try pb.addScan(t1, t1_ty, origin);
    const right = try pb.addScan(t2, t2_ty, origin);
    const keys_range = try pb.plan.addJoinKeys(self.allocator, join_keys.items);
    const root = try pb.plan.addNode(self.allocator, .{
        .join = .{
            .left = left,
            .right = right,
            .keys = keys_range,
            .lookup = lookup,
            .sub_row = sub_row,
            .result_row = result_row,
            .left_row = t1_row,
            .right_row = t2_row,
        },
    }, origin);
    return pb.finish(self, root, try self.ssaTypeFor(node.ty), origin);
}
