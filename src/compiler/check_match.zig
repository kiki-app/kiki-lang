//! Control flow: if, functions and their clauses, match, patterns and exhaustiveness. These are
//! methods of the checker's `Builder`.

const std = @import("std");
const check_type = @import("check_type.zig");
const check = @import("check.zig");

const Builder = check.Builder;
const symbol_table = @import("../base/symbol_table.zig");
const numericJoin = check.numericJoin;
const Flow = check.Flow;
const diagnostic = @import("diagnostic.zig");
const Error = check.Error;
const typed = @import("../ir/typed.zig");
const Atom = check.Atom;
const infer = @import("infer.zig");
const core = @import("../ir/core.zig");

/// Conditions are bool, arm bodies that continue unify into the chain result. A missing
/// condition (`else ->`) is the fallback and must be last. Value context
/// requires a fallback; statement context may be partial and falls through when no arm matches.
pub fn checkIf(self: *Builder, node_id: core.NodeId, allow_partial: bool) Error!typed.NodeId {
    const origin = self.core_tree.nodeOrigin(node_id);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);

    const items = self.core_tree.extras(node_id);
    const result = try self.engine.fresh(.none);
    try children.ensureTotalCapacity(self.allocator, items.len);

    var blocked = false;
    var has_fallback = false;
    // The arms' combined flow. A fallback makes the arms exhaustive, so the if's flow is
    // exactly theirs; without one, control can also fall past every arm.
    var arms_flow: ?Flow = null;
    var index: usize = 0;
    while (index + 1 < items.len) : (index += 2) {
        const raw_cond = items[index];
        const cond = if (raw_cond == core.missing_node)
            typed.missing_node
        else
            try self.checkNode(raw_cond);
        const body = try self.checkNode(items[index + 1]);
        try children.append(self.allocator, cond);
        try children.append(self.allocator, body);
        if (raw_cond == core.missing_node) {
            has_fallback = true;
            if (index + 2 < items.len) {
                try self.addDiagnostic(.else_not_last, origin);
                blocked = true;
            }
        }
        if ((raw_cond != core.missing_node and self.isErrorNode(cond)) or self.isErrorNode(body)) {
            blocked = true;
            continue;
        }
        if (raw_cond != core.missing_node) {
            if (try self.checkAgainst(self.bool_ref, cond, self.core_tree.nodeOrigin(raw_cond), .expected_bool_operand, true)) |adapted| {
                children.items[children.items.len - 2] = adapted;
            } else {
                blocked = true;
            }
        }
        const body_flow = self.flowOf(body);
        arms_flow = if (arms_flow) |prior| Flow.combine(prior, body_flow) else body_flow;
    }
    const flow: Flow = if (has_fallback)
        arms_flow orelse .continues
    else if (arms_flow) |arms|
        Flow.combine(arms, .continues)
    else
        .continues;

    var arm_slots: std.ArrayList(u32) = .empty;
    defer arm_slots.deinit(self.allocator);
    var arm: usize = 1;
    while (arm < children.items.len) : (arm += 2) {
        if (!self.isErrorNode(children.items[arm])) try arm_slots.append(self.allocator, @intCast(arm));
    }
    if (!try joinArms(self, result, children.items, arm_slots.items, origin, false)) blocked = true;

    if (!allow_partial and !has_fallback) {
        try self.addDiagnostic(.if_not_exhaustive, origin);
        blocked = true;
    }
    if (blocked) return self.errorNode(origin);

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, children.items);
    const range = try handle.commit(self.allocator);
    const ref = if (allow_partial and !has_fallback) self.void_ref else result;
    return self.addTypedFlow(.{ .tag = .@"if", .a = range.start, .b = range.len }, origin, ref, flow);
}

pub fn checkReturn(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    const origin = self.core_tree.nodeOrigin(node_id);
    var value = try self.checkNode(self.core_tree.node(node_id).returnValue());
    var blocked = self.isErrorNode(value);
    if (self.lexical.current_return_ref == 0) {
        try self.addDiagnostic(.return_outside_function, origin);
        blocked = true;
    } else if (!blocked) {
        if (try self.checkAgainst(self.lexical.current_return_ref, value, origin, .type_mismatch, false)) |adapted| {
            value = adapted;
        } else {
            blocked = true;
        }
    }
    if (blocked) return self.errorNode(origin);
    return self.addTypedFlow(.{ .tag = .@"return", .a = value }, origin, self.void_ref, .exits);
}

pub fn checkFn(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    return checkFnExpected(self, node_id, null);
}

pub fn checkFnExpected(
    self: *Builder,
    node_id: core.NodeId,
    expected_params: ?[]const infer.Ref,
) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const parts = node.func(self.core_tree);

    // A lone fn with a destructuring (non-bind) column (a record or typed pattern) is a
    // one-clause matcher in value context. Plain binding fns take the fast path below.
    for (parts.params) |param_id| {
        if (self.core_tree.node(param_id).tag != .bind_pattern) {
            return checkMatchExpected(self, &.{.{ .params = parts.params, .guard = core.missing_node, .body = parts.body }}, origin, expected_params);
        }
    }

    var param_refs: std.ArrayList(infer.Ref) = .empty;
    defer param_refs.deinit(self.allocator);
    var type_vars = check.TypeVars.init(self.allocator);
    defer type_vars.deinit();

    const scope_base = self.lexical.locals.items.len;
    defer self.lexical.locals.shrinkRetainingCapacity(scope_base);

    for (parts.params, 0..) |param_id, index| {
        const bound = self.core_tree.node(param_id).bindPattern();
        const ref = if (bound.ty != core.missing_node)
            try check_type.typeRef(self, bound.ty, &type_vars)
        else if (expected_params != null and expected_params.?.len == parts.params.len and
            self.engine.nominalId(expected_params.?[index]) != null)
            expected_params.?[index]
        else
            try self.engine.fresh(.none);
        try param_refs.append(self.allocator, ref);
        if (bound.symbol != 0) {
            try self.lexical.locals.append(self.allocator, .{ .symbol = bound.symbol, .ref = ref, .is_param = true });
        }
    }
    try self.recordLocalScope(self.core_tree.nodeOrigin(parts.body), scope_base);

    const fn_effects = try self.engine.freshEffects();
    const result_ref = try self.engine.fresh(.none);
    var body: typed.NodeId = typed.missing_node;
    {
        const frame_guard = check.FrameGuard.begin(self, fn_effects, result_ref);
        defer frame_guard.end(self);
        body = try self.checkNode(parts.body);
        if (self.isErrorNode(body)) return self.errorNode(origin);
        if (self.flowOf(body).canContinue()) {
            body = (try self.checkAgainst(result_ref, body, origin, .type_mismatch, false)) orelse
                return self.errorNode(origin);
        }
    }
    const fn_ref = try self.engine.funcWith(param_refs.items, result_ref, fn_effects);

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    for (parts.params) |param_id| {
        try handle.push(self.allocator, self.core_tree.node(param_id).bindPattern().symbol);
    }
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .@"fn", .a = body, .b = range.start, .c = parts.count }, origin, fn_ref);
}

/// A multi-clause function: each clause matches its N argument columns against patterns,
/// optionally guarded, and the bodies unify into the result. Column types are inferred
/// from the patterns (a variant column with no catch-all closes to its tags); coverage is
/// checked conservatively. Stored as [guard, body, pattern-per-column] per clause.
pub fn checkMultiFn(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    return checkMultiFnExpected(self, node_id, null);
}

pub fn checkMultiFnExpected(
    self: *Builder,
    node_id: core.NodeId,
    expected_params: ?[]const infer.Ref,
) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const raw = node.multiFn(self.core_tree);
    const clause_count = raw.count();
    if (clause_count == 0) return self.errorNode(origin);

    var clauses: std.ArrayList(ClauseView) = .empty;
    defer clauses.deinit(self.allocator);
    for (0..clause_count) |clause| {
        const item = raw.get(clause);
        const parts = self.core_tree.node(item.func).func(self.core_tree);
        try clauses.append(self.allocator, .{ .params = parts.params, .guard = item.guard, .body = parts.body });
    }
    return checkMatchExpected(self, clauses.items, origin, expected_params);
}

/// Joins the branch bodies at `slots` of `children` into `result`, the shared value of an if or a
/// match. Mixed number arms meet at the wider type whatever the arm order (an int arm next to a
/// decimal arm widens), and each arm is replaced by its adapted node so the widening runs.
/// Arms that never continue (a return, an abort) do not join. Returns false when an arm fails.
fn joinArms(
    self: *Builder,
    result: infer.Ref,
    children: []typed.NodeId,
    slots: []const u32,
    origin: Atom,
    coerce: bool,
) Error!bool {
    var join: ?typed.TypeId = null;
    // An arm that may be empty (`null`, an optional value) makes the whole result optional;
    // its concrete arms then lift into it. Any continuing view arm promotes the join to
    // view so presentation-marked strings in earlier arms coerce regardless of arm order.
    var optional_arm = false;
    var has_view = false;
    for (slots) |slot| {
        const body = children[slot];
        if (self.isErrorNode(body) or !self.flowOf(body).canContinue()) continue;
        if (self.engine.optionalInner(self.refOf(body)) != null) optional_arm = true;
        const concrete = self.engine.peekConcrete(self.refOf(body)) orelse continue;
        if (concrete == .err) continue;
        if (concrete == .view) {
            has_view = true;
            continue;
        }
        join = if (join) |previous| (numericJoin(previous, concrete) orelse previous) else concrete;
    }
    if (has_view) join = .view;
    if (join) |concrete| {
        const joined = if (optional_arm and !self.types.typeIsNullable(concrete))
            try self.types.intern(.{ .optional = concrete })
        else
            concrete;
        _ = try self.tryUnify(result, try self.engine.concrete(joined));
    }
    var ok = true;
    for (slots) |slot| {
        const body = children[slot];
        if (self.isErrorNode(body) or !self.flowOf(body).canContinue()) continue;
        if (try self.checkAgainst(result, body, origin, .type_mismatch, coerce or optional_arm)) |adapted| {
            children[slot] = adapted;
        } else {
            ok = false;
        }
    }
    return ok;
}

/// One clause of a match: its column patterns, optional guard, and body.
pub const ClauseView = struct { params: []const core.NodeId, guard: core.NodeId, body: core.NodeId };

/// Checks a list of clauses against shared column types: each clause's patterns bind into
/// its own scope, its guard is bool, and its body unifies into the result. Variant columns
/// with no catch-all close to their tags; coverage is checked conservatively. Emits a
/// multi_fn typed node carrying [guard, body, pattern-per-column] per clause.
fn checkMatchExpected(
    self: *Builder,
    clauses: []const ClauseView,
    origin: Atom,
    expected_params: ?[]const infer.Ref,
) Error!typed.NodeId {
    const column_count = clauses[0].params.len;
    var col_refs: std.ArrayList(infer.Ref) = .empty;
    defer col_refs.deinit(self.allocator);
    for (0..column_count) |col| {
        const ref = if (expected_params != null and expected_params.?.len == column_count and
            self.engine.nominalId(expected_params.?[col]) != null)
            expected_params.?[col]
        else
            try self.engine.fresh(.none);
        try col_refs.append(self.allocator, ref);
    }

    const result = try self.engine.fresh(.none);
    const effects = try self.engine.freshEffects();

    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    var body_slots: std.ArrayList(u32) = .empty;
    defer body_slots.deinit(self.allocator);
    var blocked = false;
    var type_vars = check.TypeVars.init(self.allocator);
    defer type_vars.deinit();

    // Seed column types from explicit top-level clause annotations first so nominal column
    // types unfold uniformly across every clause regardless of which clause carries `:T`.
    for (clauses) |clause| {
        if (clause.params.len != column_count) continue;
        for (clause.params, col_refs.items) |param_id, col_ref| {
            const p = self.core_tree.node(param_id);
            const ty_node: core.NodeId = switch (p.tag) {
                .bind_pattern => p.bindPattern().ty,
                .typed_pattern => p.typedPattern().ty,
                else => core.missing_node,
            };
            if (ty_node != core.missing_node) {
                const ann = try check_type.typeRef(self, ty_node, &type_vars);
                if (!try unifyRefs(self, col_ref, ann, self.core_tree.nodeOrigin(param_id))) blocked = true;
            }
        }
    }

    {
        const frame_guard = check.FrameGuard.begin(self, effects, result);
        defer frame_guard.end(self);
        for (clauses) |clause| {
            if (clause.params.len != column_count) {
                try self.addDiagnostic(.arity_mismatch, origin);
                blocked = true;
                continue;
            }
            try body_slots.append(self.allocator, @intCast(children.items.len + 1));
            if (try checkClause(self, clause, col_refs.items, &type_vars, &children)) blocked = true;
        }

        if (!try joinArms(self, result, children.items, body_slots.items, origin, true)) blocked = true;
    }

    if (!try closeVariantColumns(self, clauses, column_count, col_refs.items, origin)) blocked = true;
    if (!try checkCoverage(self, clauses, col_refs.items)) {
        try self.addDiagnostic(.match_not_exhaustive, origin);
        blocked = true;
    }
    if (blocked) return self.errorNode(origin);

    const fn_ref = try self.engine.funcWith(col_refs.items, result, effects);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, children.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .multi_fn, .a = range.start, .b = @intCast(range.len), .c = @intCast(column_count) }, origin, fn_ref);
}

/// Checks one clause and appends [guard, body, pattern-per-column] to children. Returns
/// whether the clause was blocked.
fn checkClause(
    self: *Builder,
    clause: ClauseView,
    col_refs: []const infer.Ref,
    type_vars: *check.TypeVars,
    children: *std.ArrayList(typed.NodeId),
) Error!bool {
    var blocked = false;
    const scope_base = self.lexical.locals.items.len;
    defer self.lexical.locals.shrinkRetainingCapacity(scope_base);
    var pats: std.ArrayList(typed.NodeId) = .empty;
    defer pats.deinit(self.allocator);
    for (clause.params, col_refs) |param, col_ref| {
        const pat = try checkTopPattern(self, param, col_ref, type_vars);
        if (self.isErrorNode(pat)) blocked = true;
        try pats.append(self.allocator, pat);
    }
    if (clause.guard != core.missing_node) {
        try self.recordLocalScope(self.core_tree.nodeOrigin(clause.guard), scope_base);
    }
    try self.recordLocalScope(self.core_tree.nodeOrigin(clause.body), scope_base);

    var guard_typed: typed.NodeId = typed.missing_node;
    if (clause.guard != core.missing_node) {
        guard_typed = try self.checkNode(clause.guard);
        if (self.isErrorNode(guard_typed)) {
            blocked = true;
        } else if (try self.checkAgainst(self.bool_ref, guard_typed, self.core_tree.nodeOrigin(clause.guard), .expected_bool_operand, true)) |adapted| {
            guard_typed = adapted;
        } else {
            blocked = true;
        }
    }

    const body = try self.checkNode(clause.body);
    if (self.isErrorNode(body)) blocked = true;

    try children.append(self.allocator, guard_typed);
    try children.append(self.allocator, body);
    try children.appendSlice(self.allocator, pats.items);
    return blocked;
}

/// Checks a top-level clause column pattern whose outer `:T` annotation (if any) was already
/// unified into `expected` during the `checkMatchExpected` pre-pass.
fn checkTopPattern(self: *Builder, pattern_id: core.NodeId, expected: infer.Ref, vars: *check.TypeVars) Error!typed.NodeId {
    const node = self.core_tree.node(pattern_id);
    const origin = self.core_tree.nodeOrigin(pattern_id);
    return switch (node.tag) {
        .bind_pattern => {
            const b = node.bindPattern();
            if (b.symbol != 0) {
                try self.lexical.locals.append(self.allocator, .{ .symbol = b.symbol, .ref = expected, .is_param = true });
            }
            return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.bind), .b = b.symbol }, origin, expected);
        },
        .typed_pattern => checkPattern(self, node.typedPattern().pattern, expected, vars),
        else => checkPattern(self, pattern_id, expected, vars),
    };
}

/// Unfolds one nominal layer when destructuring a nominal scrutinee with a structural pattern
/// (variant, record, list, or literal) while keeping the column's own type nominal.
fn matchTargetRef(self: *Builder, expected: infer.Ref) Error!infer.Ref {
    if (self.engine.nominalId(expected) == null) return expected;
    return (self.engine.unfoldNominal(expected) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) orelse expected;
}

/// Checks a clause column pattern against its column type, binding any names into scope,
/// and returns the typed pattern node.
fn checkPattern(self: *Builder, pattern_id: core.NodeId, expected: infer.Ref, vars: *check.TypeVars) Error!typed.NodeId {
    const node = self.core_tree.node(pattern_id);
    const origin = self.core_tree.nodeOrigin(pattern_id);
    switch (node.tag) {
        .bind_pattern => {
            const b = node.bindPattern();
            if (b.ty != core.missing_node) {
                const ann = try check_type.typeRef(self, b.ty, vars);
                if (!try unifyRefs(self, expected, ann, origin)) return self.errorNode(origin);
            }
            if (b.symbol != 0) {
                try self.lexical.locals.append(self.allocator, .{ .symbol = b.symbol, .ref = expected, .is_param = true });
            }
            return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.bind), .b = b.symbol }, origin, expected);
        },
        .typed_pattern => {
            const tp = node.typedPattern();
            const ann = try check_type.typeRef(self, tp.ty, vars);
            if (!try unifyRefs(self, expected, ann, origin)) return self.errorNode(origin);
            return checkPattern(self, tp.pattern, expected, vars);
        },
        .variant_pattern => {
            const vp = node.variantPattern();
            const tag_name = try self.types.internName(self.symbols.name(vp.tag));
            const payload_ref = try self.engine.fresh(.none);
            const shape = try self.engine.variantOf(
                &.{.{ .name = tag_name, .ref = payload_ref }},
                try self.engine.fresh(.none),
            );
            const target = try matchTargetRef(self, expected);
            if (!try unifyRefs(self, target, shape, origin)) return self.errorNode(origin);
            var sub: typed.NodeId = typed.missing_node;
            if (vp.binder == core.missing_node) {
                if (!try unifyRefs(self, payload_ref, self.void_ref, origin)) return self.errorNode(origin);
            } else {
                sub = try checkPattern(self, vp.binder, payload_ref, vars);
                if (self.isErrorNode(sub)) return self.errorNode(origin);
            }
            return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.variant), .b = tag_name, .c = sub }, origin, expected);
        },
        .int_lit, .float_lit, .bool_lit, .string_lit, .null_lit => {
            return checkLiteralPattern(self, pattern_id, expected);
        },
        // A record field's sub-pattern is lowered as an ordinary expression, so a bare
        // name reads here as a binder. The parser represents `_` with symbol 0.
        .name_ref => {
            const symbol = node.nameRef();
            if (symbol != 0) try self.lexical.locals.append(self.allocator, .{ .symbol = symbol, .ref = expected, .is_param = true });
            return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.bind), .b = symbol }, origin, expected);
        },
        .record => return checkRecordPattern(self, pattern_id, expected, vars),
        .list_pattern => return checkListPattern(self, pattern_id, expected, vars),
        else => {
            try self.addDiagnostic(.not_a_pattern, origin);
            return self.errorNode(origin);
        },
    }
}

/// A list pattern matches a list whose elements share one type: each element pattern is
/// checked against the element type, and the tail binder (when present) against the list
/// type itself. Emits a list pattern with extra [tail, elements...].
fn checkListPattern(self: *Builder, node_id: core.NodeId, expected: infer.Ref, vars: *check.TypeVars) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const parts = node.listPattern(self.core_tree);
    const elem_ref = try self.engine.fresh(.none);
    const list_ref = try self.engine.listOf(elem_ref);
    const target = try matchTargetRef(self, expected);
    if (!try unifyRefs(self, target, list_ref, origin)) return self.errorNode(origin);

    var blocked = false;
    var entries: std.ArrayList(u32) = .empty;
    defer entries.deinit(self.allocator);
    var tail_typed: typed.NodeId = typed.missing_node;
    if (parts.tail != core.missing_node) {
        const tail_tag = self.core_tree.node(parts.tail).tag;
        if (tail_tag != .bind_pattern and tail_tag != .name_ref) {
            try self.addDiagnostic(.not_a_pattern, self.core_tree.nodeOrigin(parts.tail));
            blocked = true;
        } else {
            tail_typed = try checkPattern(self, parts.tail, expected, vars);
            if (self.isErrorNode(tail_typed)) blocked = true;
        }
    }
    try entries.append(self.allocator, tail_typed);
    for (parts.elements) |element| {
        const sub = try checkPattern(self, element, elem_ref, vars);
        if (self.isErrorNode(sub)) blocked = true;
        try entries.append(self.allocator, sub);
    }
    if (blocked) return self.errorNode(origin);

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, entries.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.list), .b = range.start, .c = @intCast(parts.elements.len) }, origin, expected);
}

/// A record pattern is open, matching any record that has its named fields and binding each
/// (a pun field {w} binds the field to its own name): the same row polymorphism as .field
/// access. Extra fields are ignored unless bound through `{f | rest}`.
fn checkRecordPattern(self: *Builder, pattern_id: core.NodeId, expected: infer.Ref, vars: *check.TypeVars) Error!typed.NodeId {
    const node = self.core_tree.node(pattern_id);
    const origin = self.core_tree.nodeOrigin(pattern_id);
    // The row tail {f | rest} binds the remaining fields as a record sharing the open row.
    const tail_row = try self.engine.fresh(.none);
    var tail_sym: symbol_table.SymbolId = 0;
    if (node.rowTail() != core.missing_node) {
        const tail_node = self.core_tree.node(node.rowTail());
        if (tail_node.tag != .name_ref) {
            try self.addDiagnostic(.not_a_pattern, origin);
            return self.errorNode(origin);
        }
        tail_sym = tail_node.nameRef();
    }
    const FieldEntry = struct {
        symbol: symbol_table.SymbolId,
        name_id: u32,
        value_node: core.NodeId,
        ref: infer.Ref,
    };
    const rec = node.record(self.core_tree);
    var field_refs: std.ArrayList(infer.FieldRef) = .empty;
    defer field_refs.deinit(self.allocator);
    var field_entries: std.ArrayList(FieldEntry) = .empty;
    defer field_entries.deinit(self.allocator);
    var blocked = false;
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const field_sym = field.symbol;
        const value_node = field.value;
        if (field_sym == 0) {
            try self.addDiagnostic(.not_a_pattern, origin);
            blocked = true;
            continue;
        }
        const name_id = try check_type.fieldNameId(self, field_refs.items, field_sym, origin);
        const duplicate = for (field_refs.items) |existing| {
            if (existing.name == name_id) break true;
        } else false;
        if (duplicate) {
            blocked = true;
            continue;
        }
        const field_ref = try self.engine.fresh(.none);
        try field_refs.append(self.allocator, .{ .name = name_id, .ref = field_ref });
        try field_entries.append(self.allocator, .{
            .symbol = field_sym,
            .name_id = name_id,
            .value_node = value_node,
            .ref = field_ref,
        });
    }
    // Unify the record shape against the expected type before checking field sub-patterns so
    // nested nominal field types (e.g. `{left = ('leaf n)}`) are known when matching them.
    const shape = try self.engine.openRecordOf(field_refs.items, tail_row);
    const target = try matchTargetRef(self, expected);
    if (!try unifyRefs(self, target, shape, origin)) return self.errorNode(origin);

    var entries: std.ArrayList(u32) = .empty;
    defer entries.deinit(self.allocator);
    try entries.append(self.allocator, tail_sym);
    for (field_entries.items) |entry| {
        const sub = if (entry.value_node == core.missing_node) blk: {
            try self.lexical.locals.append(self.allocator, .{ .symbol = entry.symbol, .ref = entry.ref, .is_param = true });
            break :blk try self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.bind), .b = entry.symbol }, origin, entry.ref);
        } else try checkPattern(self, entry.value_node, entry.ref, vars);
        if (self.isErrorNode(sub)) blocked = true;
        try entries.append(self.allocator, entry.name_id);
        try entries.append(self.allocator, sub);
    }
    if (tail_sym != 0) {
        const rest_ref = try self.engine.openRecordOf(&.{}, tail_row);
        try self.lexical.locals.append(self.allocator, .{ .symbol = tail_sym, .ref = rest_ref, .is_param = true });
    }
    if (blocked) return self.errorNode(origin);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, entries.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.record), .b = range.start, .c = @intCast(field_refs.items.len) }, origin, expected);
}

fn checkLiteralPattern(self: *Builder, node_id: core.NodeId, expected: infer.Ref) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    var bits: u64 = 0;
    const lit_ref = switch (node.tag) {
        .int_lit => blk: {
            bits = node.literalBits();
            break :blk try self.engine.concrete(.int);
        },
        .float_lit => blk: {
            bits = node.literalBits();
            break :blk try self.engine.concrete(.float);
        },
        .bool_lit => blk: {
            bits = node.literalBits();
            break :blk self.bool_ref;
        },
        .string_lit => blk: {
            bits = node.stringSymbol();
            break :blk try self.engine.concrete(.string);
        },
        .null_lit => try self.engine.optionalOf(try self.engine.fresh(.none)),
        else => unreachable,
    };
    const target = try matchTargetRef(self, expected);
    if (!try unifyRefs(self, target, lit_ref, origin)) return self.errorNode(origin);
    return self.addTyped(.{ .tag = .pattern, .a = @backingInt(typed.PatternKind.lit), .b = @truncate(bits), .c = @intCast(bits >> 32) }, origin, expected);
}

pub fn unifyOrPair(self: *Builder, expected: infer.Ref, actual: infer.Ref, origin: Atom) Error!bool {
    if (try self.tryUnify(expected, actual)) return true;
    const lhs = try self.engine.resolveFresh(expected, .generalize);
    const rhs = try self.engine.resolveFresh(actual, .generalize);
    if (hasDataColumns(self, lhs) or hasDataColumns(self, rhs)) {
        try self.addDiagnostic(.untyped_columns, origin);
        return false;
    }
    try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{ .lhs = lhs, .rhs = rhs } }, null);
    return false;
}

/// Whether `ty` is an untyped read's table (or row): one that meets a written type fails
/// because the read's type has not been written, not because the two differ.
pub fn hasDataColumns(self: *Builder, ty: typed.TypeId) bool {
    return switch (self.types.get(ty)) {
        .table => |row| hasDataColumns(self, row),
        .record => |rec| rec.tail == .data,
        else => false,
    };
}

fn unifyRefs(self: *Builder, expected: infer.Ref, shape: infer.Ref, origin: Atom) Error!bool {
    return unifyRefsWithCode(self, expected, shape, origin, .type_mismatch);
}

pub fn unifyRefsWithCode(
    self: *Builder,
    expected: infer.Ref,
    shape: infer.Ref,
    origin: Atom,
    constraint_code: diagnostic.Code,
) Error!bool {
    self.engine.unify(expected, shape) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try self.diagnoseUnify(err, expected, shape, origin, constraint_code);
            return false;
        },
    };
    return true;
}

/// A column built only from variant patterns (no catch-all) is closed to exactly its
/// tags, mirroring the closed-variant exhaustiveness of a plain tag match.
fn closeVariantColumns(
    self: *Builder,
    clauses: []const ClauseView,
    column_count: usize,
    col_refs: []const infer.Ref,
    origin: Atom,
) Error!bool {
    var ok = true;
    for (0..column_count) |col| {
        if (self.engine.nominalId(col_refs[col]) != null) continue;
        var has_catch_all = false;
        var tag_names: std.ArrayList(u32) = .empty;
        defer tag_names.deinit(self.allocator);
        for (clauses) |clause| {
            if (clause.params.len != column_count) continue;
            var pat_id = clause.params[col];
            while (self.core_tree.node(pat_id).tag == .typed_pattern) {
                pat_id = self.core_tree.node(pat_id).typedPattern().pattern;
            }
            const p = self.core_tree.node(pat_id);
            if (clause.guard == core.missing_node and !coreRefutable(self, pat_id)) {
                has_catch_all = true;
            } else if (p.tag == .variant_pattern) {
                const name = try self.types.internName(self.symbols.name(p.variantPattern().tag));
                if (std.mem.findScalar(u32, tag_names.items, name) == null) {
                    try tag_names.append(self.allocator, name);
                }
            }
        }
        if (has_catch_all or tag_names.items.len == 0) continue;
        var fields: std.ArrayList(infer.FieldRef) = .empty;
        defer fields.deinit(self.allocator);
        for (tag_names.items) |name| {
            try fields.append(self.allocator, .{ .name = name, .ref = try self.engine.fresh(.none) });
        }
        const closed = try self.engine.variantOf(fields.items, infer.no_tail);
        if (!try unifyRefs(self, col_refs[col], closed, origin)) ok = false;
    }
    return ok;
}

// Maranget-style pattern matrix coverage & redundancy checking

const Pat = union(enum) {
    wildcard,
    bool_lit: bool,
    int_lit: u64,
    float_lit: u64,
    string_lit: u32,
    null_lit,
    list_nil,
    list_cons: struct { head: *const Pat, tail: *const Pat },
    variant: struct { tag: u32, payload: *const Pat },
    record: []const RecordFieldPat,
};

const RecordFieldPat = struct {
    name: u32,
    pat: *const Pat,
};

const Ctor = union(enum) {
    bool_lit: bool,
    int_lit: u64,
    float_lit: u64,
    string_lit: u32,
    null_lit,
    list_nil,
    list_cons,
    variant: u32,
    record: []const u32,

    fn arity(self: Ctor) usize {
        return switch (self) {
            .bool_lit, .int_lit, .float_lit, .string_lit, .null_lit, .list_nil => 0,
            .variant => 1,
            .list_cons => 2,
            .record => |fields| fields.len,
        };
    }
};

const wild_pat: Pat = .wildcard;
const nil_pat: Pat = .list_nil;

const PatRow = []const *const Pat;

const MatrixChecker = struct {
    builder: *Builder,
    arena: std.mem.Allocator,

    fn allocPat(self: *MatrixChecker, pat: Pat) Error!*const Pat {
        const ptr = try self.arena.create(Pat);
        ptr.* = pat;
        return ptr;
    }

    fn lowerCorePat(self: *MatrixChecker, pattern_id: core.NodeId) Error!*const Pat {
        if (pattern_id == core.missing_node) return &wild_pat;
        const node = self.builder.core_tree.node(pattern_id);
        return switch (node.tag) {
            .bind_pattern, .name_ref => &wild_pat,
            .typed_pattern => self.lowerCorePat(node.typedPattern().pattern),
            .bool_lit => self.allocPat(.{ .bool_lit = node.literalBits() != 0 }),
            .int_lit => self.allocPat(.{ .int_lit = node.literalBits() }),
            .float_lit => self.allocPat(.{ .float_lit = node.literalBits() }),
            .string_lit => self.allocPat(.{ .string_lit = node.stringSymbol() }),
            .null_lit => self.allocPat(.null_lit),
            .variant_pattern => {
                const vp = node.variantPattern();
                const tag = try self.builder.types.internName(self.builder.symbols.name(vp.tag));
                const payload = try self.lowerCorePat(vp.binder);
                return self.allocPat(.{ .variant = .{ .tag = tag, .payload = payload } });
            },
            .list_pattern => {
                const parts = node.listPattern(self.builder.core_tree);
                var cur: *const Pat = if (parts.tail == core.missing_node)
                    &nil_pat
                else
                    try self.lowerCorePat(parts.tail);
                var i = parts.elements.len;
                while (i > 0) {
                    i -= 1;
                    const head = try self.lowerCorePat(parts.elements[i]);
                    cur = try self.allocPat(.{ .list_cons = .{ .head = head, .tail = cur } });
                }
                return cur;
            },
            .record => {
                const rec = node.record(self.builder.core_tree);
                var fields: std.ArrayList(RecordFieldPat) = .empty;
                var any_refutable = false;
                for (0..rec.count()) |i| {
                    const f = rec.get(i);
                    const name = try self.builder.types.internName(self.builder.symbols.name(f.symbol));
                    const sub = try self.lowerCorePat(f.value);
                    if (sub.* != .wildcard) any_refutable = true;
                    try fields.append(self.arena, .{ .name = name, .pat = sub });
                }
                if (!any_refutable) return &wild_pat;
                return self.allocPat(.{ .record = fields.items });
            },
            else => &wild_pat,
        };
    }

    fn collectRecordFields(self: *MatrixChecker, matrix: []const PatRow, extra: ?*const Pat) Error![]const u32 {
        var names: std.ArrayList(u32) = .empty;
        for (matrix) |row| {
            if (row[0].* == .record) {
                for (row[0].record) |f| {
                    if (std.mem.findScalar(u32, names.items, f.name) == null) {
                        try names.append(self.arena, f.name);
                    }
                }
            }
        }
        if (extra) |pat| {
            if (pat.* == .record) {
                for (pat.record) |f| {
                    if (std.mem.findScalar(u32, names.items, f.name) == null) {
                        try names.append(self.arena, f.name);
                    }
                }
            }
        }
        return names.items;
    }

    fn specializeRow(self: *MatrixChecker, row: PatRow, ctor: Ctor) Error!?PatRow {
        const arity = ctor.arity();
        const rest = row[1..];
        const head = row[0].*;
        if (head == .wildcard) {
            const out = try self.arena.alloc(*const Pat, arity + rest.len);
            @memset(out[0..arity], &wild_pat);
            @memcpy(out[arity..], rest);
            return out;
        }
        switch (ctor) {
            .bool_lit => |v| if (head != .bool_lit or head.bool_lit != v) return null,
            .int_lit => |v| if (head != .int_lit or head.int_lit != v) return null,
            .float_lit => |v| if (head != .float_lit or head.float_lit != v) return null,
            .string_lit => |v| if (head != .string_lit or head.string_lit != v) return null,
            .null_lit => if (head != .null_lit) return null,
            .list_nil => if (head != .list_nil) return null,
            .list_cons => {
                if (head != .list_cons) return null;
                const out = try self.arena.alloc(*const Pat, 2 + rest.len);
                out[0] = head.list_cons.head;
                out[1] = head.list_cons.tail;
                @memcpy(out[2..], rest);
                return out;
            },
            .variant => |tag| {
                if (head != .variant or head.variant.tag != tag) return null;
                const out = try self.arena.alloc(*const Pat, 1 + rest.len);
                out[0] = head.variant.payload;
                @memcpy(out[1..], rest);
                return out;
            },
            .record => |field_names| {
                if (head != .record) return null;
                const out = try self.arena.alloc(*const Pat, field_names.len + rest.len);
                for (field_names, 0..) |fname, idx| {
                    out[idx] = for (head.record) |f| {
                        if (f.name == fname) break f.pat;
                    } else &wild_pat;
                }
                @memcpy(out[field_names.len..], rest);
                return out;
            },
        }
        return rest;
    }

    fn specializeMatrix(self: *MatrixChecker, matrix: []const PatRow, ctor: Ctor) Error![]const PatRow {
        var out: std.ArrayList(PatRow) = .empty;
        for (matrix) |row| {
            if (try self.specializeRow(row, ctor)) |spec| {
                try out.append(self.arena, spec);
            }
        }
        return out.items;
    }

    fn defaultMatrix(self: *MatrixChecker, matrix: []const PatRow) Error![]const PatRow {
        var out: std.ArrayList(PatRow) = .empty;
        for (matrix) |row| {
            if (row[0].* == .wildcard) {
                try out.append(self.arena, row[1..]);
            }
        }
        return out.items;
    }

    fn specializeTypes(self: *MatrixChecker, col_types: []const typed.TypeId, ctor: Ctor) Error![]const typed.TypeId {
        const arity = ctor.arity();
        const rest = col_types[1..];
        if (arity == 0) return rest;
        const out = try self.arena.alloc(typed.TypeId, arity + rest.len);
        const col_ty = self.builder.types.unfolded(col_types[0]);
        switch (ctor) {
            .list_cons => {
                out[0] = switch (self.builder.types.get(col_ty)) {
                    .list => |elem| elem,
                    else => .void,
                };
                out[1] = col_types[0];
            },
            .variant => |tag| {
                out[0] = switch (self.builder.types.get(col_ty)) {
                    .variant => |v| for (v.fields) |f| {
                        if (f.name == tag) break f.ty;
                    } else .void,
                    else => .void,
                };
            },
            .record => |field_names| {
                const rec_fields = switch (self.builder.types.get(col_ty)) {
                    .record => |r| r.fields,
                    else => &.{},
                };
                for (field_names, 0..) |fname, idx| {
                    out[idx] = for (rec_fields) |f| {
                        if (f.name == fname) break f.ty;
                    } else .void;
                }
            },
            else => unreachable,
        }
        @memcpy(out[arity..], rest);
        return out;
    }

    /// Maranget's `U(P, q)`: true iff pattern vector `q` matches at least one value not already
    /// matched by any row of `matrix`.
    fn useful(self: *MatrixChecker, matrix: []const PatRow, col_types: []const typed.TypeId, q: PatRow) Error!bool {
        if (matrix.len == 0) return true;
        if (q.len == 0) return false;

        // Case 1: q[0] is a concrete constructor; specialize matrix, types, and q on it.
        const head_ctor: ?Ctor = switch (q[0].*) {
            .wildcard => null,
            .bool_lit => |v| .{ .bool_lit = v },
            .int_lit => |v| .{ .int_lit = v },
            .float_lit => |v| .{ .float_lit = v },
            .string_lit => |v| .{ .string_lit = v },
            .null_lit => .null_lit,
            .list_nil => .list_nil,
            .list_cons => .list_cons,
            .variant => |v| .{ .variant = v.tag },
            .record => .{ .record = try self.collectRecordFields(matrix, q[0]) },
        };
        if (head_ctor) |ctor| {
            const spec_q = (try self.specializeRow(q, ctor)).?;
            const spec_m = try self.specializeMatrix(matrix, ctor);
            const spec_t = try self.specializeTypes(col_types, ctor);
            return self.useful(spec_m, spec_t, spec_q);
        }

        // Case 2: q[0] is wildcard; inspect constructors appearing in column 0 of `matrix`.
        var saw_true = false;
        var saw_false = false;
        var saw_nil = false;
        var saw_cons = false;
        var saw_record = false;
        var variant_tags: std.ArrayList(u32) = .empty;
        for (matrix) |row| {
            switch (row[0].*) {
                .bool_lit => |v| if (v) {
                    saw_true = true;
                } else {
                    saw_false = true;
                },
                .list_nil => saw_nil = true,
                .list_cons => saw_cons = true,
                .record => saw_record = true,
                .variant => |v| {
                    if (std.mem.findScalar(u32, variant_tags.items, v.tag) == null) {
                        try variant_tags.append(self.arena, v.tag);
                    }
                },
                .wildcard, .int_lit, .float_lit, .string_lit, .null_lit => {},
            }
        }

        // Complete signature checks:
        if (saw_record) {
            const fields = try self.collectRecordFields(matrix, null);
            const ctor: Ctor = .{ .record = fields };
            const spec_q = (try self.specializeRow(q, ctor)).?;
            return self.useful(
                try self.specializeMatrix(matrix, ctor),
                try self.specializeTypes(col_types, ctor),
                spec_q,
            );
        }
        if (saw_true and saw_false) {
            for ([_]bool{ true, false }) |b| {
                const ctor: Ctor = .{ .bool_lit = b };
                if (try self.useful(try self.specializeMatrix(matrix, ctor), col_types[1..], q[1..])) return true;
            }
            return false;
        }
        if (saw_nil and saw_cons) {
            if (try self.useful(try self.specializeMatrix(matrix, .list_nil), col_types[1..], q[1..])) return true;
            const cons_q = (try self.specializeRow(q, .list_cons)).?;
            return self.useful(
                try self.specializeMatrix(matrix, .list_cons),
                try self.specializeTypes(col_types, .list_cons),
                cons_q,
            );
        }
        if (variant_tags.items.len > 0) {
            const col_ty = self.builder.types.unfolded(col_types[0]);
            if (self.builder.types.get(col_ty) == .variant) {
                const v = self.builder.types.get(col_ty).variant;
                if (v.tail == .none and v.fields.len > 0) {
                    var all_covered = true;
                    for (v.fields) |f| {
                        if (std.mem.findScalar(u32, variant_tags.items, f.name) == null) {
                            all_covered = false;
                            break;
                        }
                    }
                    if (all_covered) {
                        for (v.fields) |f| {
                            const ctor: Ctor = .{ .variant = f.name };
                            const spec_q = (try self.specializeRow(q, ctor)).?;
                            if (try self.useful(
                                try self.specializeMatrix(matrix, ctor),
                                try self.specializeTypes(col_types, ctor),
                                spec_q,
                            )) return true;
                        }
                        return false;
                    }
                }
            }
        }

        // Incomplete signature (or all wildcards): check the default matrix.
        return self.useful(try self.defaultMatrix(matrix), col_types[1..], q[1..]);
    }
};

/// Checks pattern-matrix coverage and redundancy for `clauses`: emits a warning for any clause
/// already subsumed by preceding guardless clauses, and returns whether the guardless clauses
/// exhaustively cover every value of `col_refs`.
fn checkCoverage(self: *Builder, clauses: []const ClauseView, col_refs: []const infer.Ref) Error!bool {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const column_count = col_refs.len;
    const col_types = try arena.alloc(typed.TypeId, column_count);
    for (col_refs, 0..) |ref, i| {
        col_types[i] = try self.engine.resolveFresh(ref, .generalize);
    }

    var checker: MatrixChecker = .{ .builder = self, .arena = arena };
    var matrix: std.ArrayList(PatRow) = .empty;
    for (clauses) |clause| {
        if (clause.params.len != column_count) continue;
        const row = try arena.alloc(*const Pat, column_count);
        for (clause.params, 0..) |param, c| {
            row[c] = try checker.lowerCorePat(param);
        }
        if (!try checker.useful(matrix.items, col_types, row)) {
            const clause_origin = if (clause.params.len > 0)
                self.core_tree.nodeOrigin(clause.params[0])
            else
                self.core_tree.nodeOrigin(clause.body);
            try self.addWarning(.match_redundant_clause, clause_origin, .none);
        }
        // Guarded clauses may fail at runtime, so they do not cover values for later clauses.
        if (clause.guard == core.missing_node) {
            try matrix.append(arena, row);
        }
    }

    const wild_row = try arena.alloc(*const Pat, column_count);
    @memset(wild_row, &wild_pat);
    return !try checker.useful(matrix.items, col_types, wild_row);
}

/// A pattern is refutable when matching it can fail at runtime: variant tags and literals
/// test, while binds and wildcards always match. A record is refutable iff a field is.
fn coreRefutable(self: *Builder, pattern_id: core.NodeId) bool {
    const node = self.core_tree.node(pattern_id);
    return switch (node.tag) {
        .bind_pattern, .name_ref => false,
        .typed_pattern => coreRefutable(self, node.typedPattern().pattern),
        .variant_pattern => true,
        .int_lit, .float_lit, .bool_lit, .string_lit, .null_lit => true,
        .record => {
            const rec = node.record(self.core_tree);
            for (0..rec.count()) |i| {
                const field = rec.get(i);
                if (field.value != core.missing_node and coreRefutable(self, field.value)) return true;
            }
            return false;
        },
        // A list pattern always tests length, so it is refutable regardless of its elements.
        .list_pattern => true,
        else => true,
    };
}
