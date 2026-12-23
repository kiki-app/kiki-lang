//! Pattern-matching and multi-clause function lowering (`Builder` methods).

const std = @import("std");
const lower = @import("lower.zig");
const obj_mod = @import("../runtime/object.zig");
const ssa = @import("../ir/ssa.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");
const source_mod = @import("../base/source.zig");

const Atom = source_mod.Atom;
const Builder = lower.Builder;
const Error = lower.Error;

pub fn lowerMultiFn(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const fn_ty = self.types.unfolded(try self.substTy(node.ty));
    if (self.typeHasVar(fn_ty)) return self.unsupported(.polymorphic_value_unsupported, origin);
    const func = switch (self.types.get(fn_ty)) {
        .func => |f| f,
        else => return error.Unsupported,
    };
    const param_types = func.params;
    const ret_ty = func.ret;
    const effects_ty = func.effects;

    var params = try std.ArrayList(Builder.ClosureParam).initCapacity(self.allocator, param_types.len);
    defer params.deinit(self.allocator);
    for (param_types) |param_ty| {
        params.appendAssumeCapacity(.{ .symbol = 0, .ty = try self.ssaTypeFor(param_ty) });
    }

    const MatchBody = struct {
        param_types: []const typed.TypeId,
        node: typed.Node,
        ret_ty: typed.TypeId,
        origin: Atom,

        pub fn emit(ctx: @This(), b: *Builder, scrutinees: []const ssa.ValueId) Error!?ssa.ValueId {
            return b.compileMatch(scrutinees, ctx.param_types, ctx.node, ctx.ret_ty, ctx.origin);
        }
    };

    return self.lowerClosure(.{
        .params = params.items,
        .claim_recursion = true,
        .effects = self.types.classifyEffectRow(effects_ty),
        .closure_ty = fn_ty,
        .origin = origin,
    }, &.{node_id}, MatchBody{
        .param_types = param_types,
        .node = node,
        .ret_ty = ret_ty,
        .origin = origin,
    });
}

/// Tests each clause's column patterns in turn; on any failure control falls to the next
/// clause. A matched clause binds its names, checks its guard, and evaluates its body in
/// tail position, jumping to the join. The final clause is the fallthrough (untested): the
/// checker has guaranteed it is a catch-all or the closing tag of a covered variant.
///
/// Column order is left-to-right here; a future decision-tree pass can reorder columns
/// without changing callers, since the matrix is passed whole.
pub fn compileMatch(
    self: *Builder,
    scrutinees: []const ssa.ValueId,
    column_types: []const typed.TypeId,
    node: typed.Node,
    result_ty: typed.TypeId,
    origin: Atom,
) Error!?ssa.ValueId {
    const multi_fn = node.multiFn(self.typed_tree);
    // A single-clause destructuring function (`fn {x, y} -> ...`) needs no join block; keeping
    // it single-block lets downstream inlining and blending vectorize calls to it.
    if (multi_fn.count() == 1) {
        const clause = multi_fn.clause(0);
        if (clause.guard == typed.missing_node) {
            const scope = lower.LocalScopeGuard.begin(self);
            defer scope.end(self);
            for (clause.patterns, scrutinees, column_types) |pat, value, ty| {
                try self.bindPattern(pat, value, ty);
            }
            return self.lowerTail(clause.body);
        }
    }

    var jump_ops: std.ArrayList(ssa.ValueId) = .empty;
    defer jump_ops.deinit(self.allocator);

    for (0..multi_fn.count()) |clause_idx| {
        const clause = multi_fn.clause(clause_idx);
        const is_last = clause_idx + 1 == multi_fn.count();

        var fail_branches: std.ArrayList(ssa.ValueId) = .empty;
        defer fail_branches.deinit(self.allocator);
        {
            const scope = lower.LocalScopeGuard.begin(self);
            defer scope.end(self);

            if (is_last) {
                for (clause.patterns, scrutinees, column_types) |pat, value, ty| {
                    try self.bindPattern(pat, value, ty);
                }
            } else {
                for (clause.patterns, scrutinees, column_types) |pat, value, ty| {
                    try self.matchPattern(pat, value, ty, &fail_branches);
                }
                if (clause.guard != typed.missing_node) {
                    const cond = try self.lowerNode(clause.guard);
                    const branch_op = try self.program.addOp(self.current_function, .{
                        .tag = .branch,
                        .a = cond,
                    }, origin, .void);
                    self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
                    try fail_branches.append(self.allocator, branch_op);
                }
            }

            const value = try self.lowerTail(clause.body);
            if (value) |carried| {
                const args = try self.addExtra(&.{carried});
                try jump_ops.append(self.allocator, try self.program.addOp(self.current_function, .{
                    .tag = .jump,
                    .b = args,
                    .c = 1,
                }, origin, .void));
            }
        }

        if (!is_last) {
            if (fail_branches.items.len == 0) break;
            const next_block = try self.program.startBlock(self.current_function);
            for (fail_branches.items) |branch_op| self.opAt(branch_op).c = next_block;
        }
    }

    if (jump_ops.items.len == 0) return null;
    const join_block = try self.program.startBlock(self.current_function);
    for (jump_ops.items) |jump_op| self.opAt(jump_op).data = join_block;
    return try self.program.addArg(self.current_function, try self.ssaTypeFor(result_ty));
}

/// Emits the runtime tests and bindings for a refutable pattern against a value; each
/// failing test branches to a block recorded in fail_branches (patched to the next
/// clause) and continues, inline, in a fresh block on success.
pub fn matchPattern(
    self: *Builder,
    pat_id: typed.NodeId,
    value: ssa.ValueId,
    ty: typed.TypeId,
    fail_branches: *std.ArrayList(ssa.ValueId),
) Error!void {
    const p = self.typed_tree.node(pat_id);
    const origin = self.typed_tree.nodeOrigin(pat_id);
    switch (p.patternKind()) {
        .bind => if (p.b != 0) try self.locals.append(self.allocator, .{
            .symbol = p.b,
            .value = value,
            .function = self.current_function,
        }),
        .lit => {
            const expected = try self.constForPattern(p, ty, origin);
            try self.testAndBranch(.eq, value, expected, origin, fail_branches);
        },
        .variant => {
            const tag_val = try self.program.addOp(self.current_function, .{
                .tag = .variant,
                .a = value,
            }, origin, .int);
            const expected = try self.program.addOp(self.current_function, .{
                .tag = .const_val,
                .data = p.b,
            }, origin, .int);
            try self.testAndBranch(.eq, tag_val, expected, origin, fail_branches);
            if (p.c != typed.missing_node) {
                const payload_ty = try self.substTy(self.typed_tree.node(p.c).ty);
                const payload = try self.payloadValue(value, payload_ty, origin);
                try self.matchPattern(p.c, payload, payload_ty, fail_branches);
            }
        },
        .record => try self.matchRecord(pat_id, value, ty, fail_branches),
        .list => try self.matchList(pat_id, value, ty, fail_branches),
    }
}

/// Tests a list pattern: the length must equal (exact) or reach (open) the element count,
/// then each element is projected by index and the tail bound to the remaining slice. With
/// fail_branches null the length is taken on faith (the clause is the known fallthrough).
pub fn matchList(
    self: *Builder,
    pat_id: typed.NodeId,
    value: ssa.ValueId,
    ty: typed.TypeId,
    fail_branches: ?*std.ArrayList(ssa.ValueId),
) Error!void {
    const p = self.typed_tree.node(pat_id);
    const origin = self.typed_tree.nodeOrigin(pat_id);
    const lp = p.patternList(self.typed_tree);
    if (lp.elements.len > 255) return self.unsupported(.cell_lowering_unsupported, origin);
    const elem_ty = try self.listElementType(ty);
    if (fail_branches) |branches| {
        const len_val = try self.program.addOp(self.current_function, .{
            .tag = .len,
            .a = value,
        }, origin, .int);
        const want = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = @intCast(lp.elements.len),
        }, origin, .int);
        if (lp.tail == typed.missing_node) {
            try self.testAndBranch(.eq, len_val, want, origin, branches);
        } else {
            try self.testAndBranch(.ge, len_val, want, origin, branches);
        }
    }
    for (lp.elements, 0..) |elem_pat, i| {
        const elem_val = try self.program.addOp(self.current_function, .{
            .tag = .get_item,
            .a = value,
            .data = @intCast(i),
        }, origin, try self.ssaTypeFor(elem_ty));
        if (fail_branches) |branches| {
            try self.matchPattern(elem_pat, elem_val, elem_ty, branches);
        } else {
            try self.bindPattern(elem_pat, elem_val, elem_ty);
        }
    }
    if (lp.tail != typed.missing_node) {
        const tail_node = self.typed_tree.node(lp.tail);
        if (tail_node.patternKind() != .bind or tail_node.b != 0) {
            const tail_val = try self.program.addOp(self.current_function, .{
                .tag = .slice_tail,
                .a = value,
                .data = @intCast(lp.elements.len),
            }, origin, try self.ssaTypeFor(ty));
            try self.bindPattern(lp.tail, tail_val, ty);
        }
    }
}

pub fn listElementType(self: *Builder, ty: typed.TypeId) Error!typed.TypeId {
    const sty = self.types.unfolded(try self.substTy(ty));
    return switch (self.types.get(sty)) {
        .list => |elem| elem,
        else => error.Unsupported,
    };
}

/// Projects each named field of a record pattern and matches its sub-pattern. With
/// fail_branches null the fields are bound irrefutably (catch-all / known clause).
pub fn matchRecord(
    self: *Builder,
    pat_id: typed.NodeId,
    value: ssa.ValueId,
    ty: typed.TypeId,
    fail_branches: ?*std.ArrayList(ssa.ValueId),
) Error!void {
    const p = self.typed_tree.node(pat_id);
    const origin = self.typed_tree.nodeOrigin(pat_id);
    const row = try self.recordRowForType(ty);
    const fields = row.fields;
    const rec = p.patternRecord(self.typed_tree);
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const name_id = field.name;
        const sub = field.pattern;
        const written = type_table.Table.writtenIndexOfName(fields, name_id) orelse return error.Unsupported;
        const field_ty = fields[written].ty;
        const position: u32 = @intCast(self.types.canonicalIndex(fields, written));
        const field_value = try self.program.addOp(self.current_function, .{
            .tag = .get_field,
            .a = value,
            .data = position,
        }, origin, try self.ssaTypeFor(field_ty));
        if (fail_branches) |branches| {
            try self.matchPattern(sub, field_value, field_ty, branches);
        } else {
            try self.bindPattern(sub, field_value, field_ty);
        }
    }
    if (rec.tail != 0) try self.bindRecordRest(pat_id, value, fields, row.tail, rec);
}

/// Binds a record pattern's {... | rest} tail to a fresh record of the unmatched fields,
/// projecting each from the scrutinee and reassembling them: the record-restriction dual of
/// the list tail slice.
pub fn bindRecordRest(
    self: *Builder,
    pat_id: typed.NodeId,
    value: ssa.ValueId,
    fields: []const type_table.Field,
    row_tail: typed.TypeId,
    rec: anytype,
) Error!void {
    const origin = self.typed_tree.nodeOrigin(pat_id);
    if (row_tail != .none) return self.unsupported(.open_row_unsupported, origin);
    var matched: std.ArrayList(u32) = .empty;
    defer matched.deinit(self.allocator);
    for (0..rec.count()) |i| try matched.append(self.allocator, rec.get(i).name);

    var rest_fields: std.ArrayList(type_table.Field) = .empty;
    defer rest_fields.deinit(self.allocator);
    var positions: std.ArrayList(u32) = .empty;
    defer positions.deinit(self.allocator);
    for (fields, 0..) |field, i| {
        if (std.mem.findScalar(u32, matched.items, field.name) != null) continue;
        if (type_abi.dataTypeFor(self.types, field.ty) == null) return self.unsupported(.field_storage_unsupported, origin);
        try rest_fields.append(self.allocator, field);
        try positions.append(self.allocator, @intCast(self.types.canonicalIndex(fields, i)));
    }
    if (rest_fields.items.len > obj_mod.max_table_columns) return self.unsupported(.record_width_exceeds_limit, origin);

    const rest_ty = try self.types.intern(.{ .record = .{ .fields = rest_fields.items } });
    const rest_rec = self.types.get(rest_ty).record;
    const slots = try self.allocator.alloc(u32, rest_fields.items.len);
    defer self.allocator.free(slots);
    for (rest_fields.items, positions.items, 0..) |field, pos, j| {
        const field_value = try self.program.addOp(self.current_function, .{
            .tag = .get_field,
            .a = value,
            .data = pos,
        }, origin, try self.ssaTypeFor(field.ty));
        slots[rest_rec.canonicalSlot(j)] = field_value;
    }
    const start = try self.addExtra(slots);
    const rest_val = try self.program.addOp(self.current_function, .{
        .tag = .make_record,
        .b = start,
        .c = @intCast(slots.len),
        .data = @backingInt(rest_ty),
    }, origin, rest_ty);
    try self.locals.append(self.allocator, .{
        .symbol = rec.tail,
        .value = rest_val,
        .function = self.current_function,
    });
}

pub fn recordRowForType(self: *Builder, ty: typed.TypeId) Error!type_table.RecordType {
    const sty = self.types.unfolded(try self.substTy(ty));
    const rec = switch (self.types.get(sty)) {
        .record => |rec| rec,
        else => return error.Unsupported,
    };
    if (rec.tail != .none and rec.tail != .dynamic and rec.tail != .data) return error.Unsupported;
    return rec;
}

pub fn recordFieldsForType(self: *Builder, ty: typed.TypeId) Error![]const type_table.Field {
    return (try self.recordRowForType(ty)).fields;
}

/// Binds an irrefutable pattern (catch-all clause or known variant) without emitting any
/// test: a variant whose tag is already established still unboxes its payload.
pub fn bindPattern(self: *Builder, pat_id: typed.NodeId, value: ssa.ValueId, ty: typed.TypeId) Error!void {
    const p = self.typed_tree.node(pat_id);
    const origin = self.typed_tree.nodeOrigin(pat_id);
    switch (p.patternKind()) {
        .bind => if (p.b != 0) try self.locals.append(self.allocator, .{
            .symbol = p.b,
            .value = value,
            .function = self.current_function,
        }),
        .variant => if (p.c != typed.missing_node) {
            const payload_ty = try self.substTy(self.typed_tree.node(p.c).ty);
            const payload = try self.payloadValue(value, payload_ty, origin);
            try self.bindPattern(p.c, payload, payload_ty);
        },
        .lit => {},
        .record => try self.matchRecord(pat_id, value, ty, null),
        .list => try self.matchList(pat_id, value, ty, null),
    }
}

pub fn testAndBranch(
    self: *Builder,
    comptime tag: ssa.OpTag,
    lhs: ssa.ValueId,
    rhs: ssa.ValueId,
    origin: Atom,
    fail_branches: *std.ArrayList(ssa.ValueId),
) Error!void {
    const cmp = try self.program.addOp(self.current_function, .{
        .tag = tag,
        .a = lhs,
        .b = rhs,
    }, origin, .bool);
    const branch_op = try self.program.addOp(self.current_function, .{
        .tag = .branch,
        .a = cmp,
    }, origin, .void);
    self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
    try fail_branches.append(self.allocator, branch_op);
}

pub fn payloadValue(self: *Builder, value: ssa.ValueId, payload_ty: typed.TypeId, origin: Atom) Error!ssa.ValueId {
    if (self.types.unfolded(payload_ty) == .void) {
        return self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = 0,
        }, origin, .void);
    }
    return self.program.addOp(self.current_function, .{
        .tag = .unbox,
        .a = value,
    }, origin, try self.ssaTypeFor(payload_ty));
}

pub fn constForPattern(self: *Builder, p: typed.Node, ty: typed.TypeId, origin: Atom) Error!ssa.ValueId {
    const sty = try self.ssaTypeFor(ty);
    const bits = p.patternLitBits();
    return self.program.addOp(self.current_function, .{
        .tag = if (ssa.regClass(self.types, sty) == .object) .const_str else .const_val,
        .data = bits,
    }, origin, sty);
}

pub fn collectPatternBinders(self: *Builder, pat_id: typed.NodeId, bound: *std.ArrayList(u32)) Error!void {
    const p = self.typed_tree.node(pat_id);
    switch (p.patternKind()) {
        .bind => if (p.b != 0) try bound.append(self.allocator, p.b),
        .variant => if (p.c != typed.missing_node) try self.collectPatternBinders(p.c, bound),
        .lit => {},
        .record => {
            const rec = p.patternRecord(self.typed_tree);
            if (rec.tail != 0) try bound.append(self.allocator, rec.tail);
            for (0..rec.count()) |i| {
                try self.collectPatternBinders(rec.get(i).pattern, bound);
            }
        },
        .list => {
            const lp = p.patternList(self.typed_tree);
            if (lp.tail != typed.missing_node) try self.collectPatternBinders(lp.tail, bound);
            for (lp.elements) |element| try self.collectPatternBinders(element, bound);
        },
    }
}
