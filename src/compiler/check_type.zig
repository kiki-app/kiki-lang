//! Type expressions, type annotations, refined type validation, and field-name interning
//! (`Builder` methods).

const std = @import("std");
const check = @import("check.zig");
const core = @import("../ir/core.zig");
const infer = @import("infer.zig");
const sym = @import("../base/symbol.zig");
const symbol_table = @import("../base/symbol_table.zig");
const refined = @import("../base/refined.zig");
const typed = @import("../ir/typed.zig");
const type_table = @import("../runtime/type_table.zig");

const Atom = check.Atom;
const Builder = check.Builder;
const Error = check.Error;
const TypeVars = check.TypeVars;

/// A bare :T evaluates to the interned type, the same representation type-of yields,
/// so printed types compare and round-trip as values.
pub fn checkTypeExpr(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const ref = try annotationRef(self, node.typeExpr());
    const ty = try self.types.observable(try self.engine.resolveFresh(ref, .generalize));
    return self.addTyped(
        typed.literalNode(@backingInt(ty)),
        origin,
        try self.engine.concrete(.type),
    );
}

/// Validates a string literal being refined to email/url; non-literal strings are rejected so
/// invalid values cannot be forged (dynamic strings go through `parse.email` / `parse.url`).
/// Returns false after diagnosing an invalid literal or dynamic cast.
pub fn validateRefined(self: *Builder, target: typed.TypeId, value_node: core.NodeId, origin: Atom) Error!bool {
    const node = self.core_tree.node(value_node);
    if (node.tag != .string_lit) {
        try self.addDiagnosticFull(.refined_cast_needs_parse, origin, .{ .ty = target }, null);
        return false;
    }
    const bytes = self.symbols.name(node.stringSymbol());
    const ok = if (target == .email) refined.isValidEmail(bytes) else refined.isValidUrl(bytes);
    if (!ok) {
        try self.addDiagnostic(.invalid_refined_literal, origin);
        return false;
    }
    return true;
}

pub const TypeVarMode = enum {
    /// Free single-letter / class-prefixed names introduce fresh type variables (annotations, `:T`).
    implicit_allowed,
    /// Only explicitly bound parameters in `vars` are valid type variables (nominal type bodies).
    explicit_only,
};

/// Builds the inference ref of one annotation, scoping its variable spellings.
pub fn annotationRef(self: *Builder, node_id: core.NodeId) Error!infer.Ref {
    var vars = TypeVars.init(self.allocator);
    defer vars.deinit();
    return typeRefWithMode(self, node_id, &vars, .implicit_allowed);
}

/// Evaluates a dedicated `type_*` core node in type context, allowing implicit type variables.
pub fn typeRef(self: *Builder, node_id: core.NodeId, vars: *TypeVars) Error!infer.Ref {
    return typeRefWithMode(self, node_id, vars, .implicit_allowed);
}

/// Evaluates a dedicated `type_*` core node in type context.
pub fn typeRefWithMode(self: *Builder, node_id: core.NodeId, vars: *TypeVars, mode: TypeVarMode) Error!infer.Ref {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    switch (node.tag) {
        .missing => return self.engine.fresh(.none),
        .type_name => return typeRefForName(self, node.typeName(), origin, vars, mode),
        .type_member => {
            const access = node.typeMember();
            const ty = (try resolveModuleType(self, access.receiver, access.member, origin)) orelse
                return self.engine.fresh(.none);
            return checkBareNominal(self, ty, origin);
        },
        .type_optional => return self.engine.optionalOf(try typeRefWithMode(self, node.typeOptionalInner(), vars, mode)),
        .type_list => return self.engine.listOf(try typeRefWithMode(self, node.typeListElem(), vars, mode)),
        .type_record => {
            const rec = node.typeFields(self.core_tree);
            var fields: std.ArrayList(infer.FieldRef) = .empty;
            defer fields.deinit(self.allocator);
            for (0..rec.count()) |i| {
                const field = rec.get(i);
                const ref = try typeRefWithMode(self, field.value, vars, mode);
                try fields.append(self.allocator, .{
                    .name = try fieldNameId(self, fields.items, field.symbol, origin),
                    .ref = ref,
                });
            }
            return rowWithTail(self, fields.items, node.rowTail(), vars, mode);
        },
        .type_table => {
            const cols = node.typeFields(self.core_tree);
            var fields: std.ArrayList(infer.FieldRef) = .empty;
            defer fields.deinit(self.allocator);
            for (0..cols.count()) |index| {
                const col = cols.get(index);
                const ref = if (col.value != core.missing_node)
                    try typeRefWithMode(self, col.value, vars, mode)
                else
                    try self.engine.fresh(.none);
                try fields.append(self.allocator, .{
                    .name = try fieldNameId(self, fields.items, col.symbol, origin),
                    .ref = ref,
                });
            }
            return self.engine.tableOf(try rowWithTail(self, fields.items, node.rowTail(), vars, mode));
        },
        .type_one_of => {
            const arms = node.typeFields(self.core_tree);
            var fields: std.ArrayList(infer.FieldRef) = .empty;
            defer fields.deinit(self.allocator);
            for (0..arms.count()) |index| {
                const arm = arms.get(index);
                const ref = if (arm.value != core.missing_node)
                    try typeRefWithMode(self, arm.value, vars, mode)
                else
                    try self.engine.concrete(.void);
                try fields.append(self.allocator, .{
                    .name = try fieldNameId(self, fields.items, arm.symbol, origin),
                    .ref = ref,
                });
            }
            return variantWithTail(self, fields.items, node.rowTail(), vars, mode);
        },
        .type_fn => return fnTypeRef(self, node_id, vars, mode),
        // Type applications: `(task T)`, `(state T)`, `(face T)`, `(dict K V)`, and parameterized user types `(pair a b)`.
        .type_apply => {
            const parts = node.typeApply(self.core_tree);
            const callee = self.core_tree.node(parts.callee);
            if (callee.tag == .type_name) {
                const name = self.symbols.name(callee.typeName());
                if (parts.args.len == 1 and std.mem.eql(u8, name, "task")) {
                    return self.engine.taskOf(try typeRefWithMode(self, parts.args[0], vars, mode));
                }
                if (parts.args.len == 1 and std.mem.eql(u8, name, "state")) {
                    return stateWidgetRef(self, try typeRefWithMode(self, parts.args[0], vars, mode));
                }
                if (parts.args.len == 1 and std.mem.eql(u8, name, "face")) {
                    return self.engine.faceOf(try typeRefWithMode(self, parts.args[0], vars, mode));
                }
                if (parts.args.len == 2 and std.mem.eql(u8, name, "dict")) {
                    return self.engine.dictOf(
                        try typeRefWithMode(self, parts.args[0], vars, mode),
                        try typeRefWithMode(self, parts.args[1], vars, mode),
                    );
                }
            }
            if (try resolveAppliedNominal(self, parts.callee, origin)) |nominal_id| {
                const expected = self.types.nominalParamCount(nominal_id);
                if (expected == 0 or parts.args.len != expected) {
                    try self.addDiagnostic(.arity_mismatch, origin);
                    return self.engine.fresh(.none);
                }
                var arg_refs: std.ArrayList(infer.Ref) = .empty;
                defer arg_refs.deinit(self.allocator);
                for (parts.args) |arg| {
                    try arg_refs.append(self.allocator, try typeRefWithMode(self, arg, vars, mode));
                }
                return self.engine.namedAppOf(nominal_id, arg_refs.items);
            }
            try self.addDiagnostic(.not_a_type, origin);
            return self.engine.fresh(.none);
        },
        else => {
            try self.addDiagnostic(.not_a_type, origin);
            return self.engine.fresh(.none);
        },
    }
}

fn fnTypeRef(self: *Builder, node_id: core.NodeId, vars: *TypeVars, mode: TypeVarMode) Error!infer.Ref {
    const tf = self.core_tree.node(node_id).typeFn(self.core_tree);
    var params: std.ArrayList(infer.Ref) = .empty;
    defer params.deinit(self.allocator);
    for (tf.params) |param_id| {
        try params.append(self.allocator, try typeRefWithMode(self, param_id, vars, mode));
    }

    const ret = try typeRefWithMode(self, tf.ret, vars, mode);
    if (tf.effects.len == 0) {
        return self.engine.funcOf(params.items, ret);
    }
    var entries: std.ArrayList(infer.FieldRef) = .empty;
    defer entries.deinit(self.allocator);
    for (tf.effects) |eff_id| {
        const tag_node = self.core_tree.node(eff_id);
        if (tag_node.tag != .effect) {
            try self.addDiagnostic(.not_a_type, self.core_tree.nodeOrigin(eff_id));
            continue;
        }
        const name_id = try self.types.internName(self.symbols.name(tag_node.effect()));
        const duplicate = for (entries.items) |existing| {
            if (existing.name == name_id) break true;
        } else false;
        if (duplicate) continue;
        // The operation signature is not written; unification fills it.
        try entries.append(self.allocator, .{
            .name = name_id,
            .ref = try self.engine.fresh(.none),
        });
    }
    const effects = if (entries.items.len > 0)
        try self.engine.openRecordOf(entries.items, try self.engine.freshEffectTail())
    else
        try self.engine.freshEffects();
    return self.engine.funcWith(params.items, ret, effects);
}

fn stateWidgetRef(self: *Builder, elem: infer.Ref) Error!infer.Ref {
    const default_name = try self.types.internName("default");
    // `state a` describes the observable value type, not one exact state-spec record
    // shape. Keep the spec row open so a function over widgets composes with every face
    // and with semantic metadata such as field labels.
    const row = try self.engine.openRecordOf(
        &.{.{ .name = default_name, .ref = elem }},
        try self.engine.fresh(.none),
    );
    return self.engine.widgetOf(row);
}

fn rowTailRef(self: *Builder, tail_id: core.NodeId, vars: *TypeVars, mode: TypeVarMode) Error!?infer.Ref {
    if (tail_id == core.missing_node) return null;
    const tail = self.core_tree.node(tail_id);
    const origin = self.core_tree.nodeOrigin(tail_id);
    if (tail.tag != .type_name) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return null;
    }
    const symbol = tail.typeName();
    if (primForSymbol(symbol) != null) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return null;
    }
    if (vars.get(symbol)) |existing| {
        if (!self.engine.isUnconstrained(existing)) {
            try self.addDiagnostic(.invalid_row_tail, origin);
            return null;
        }
        return existing;
    }
    const constraint = typeVarConstraint(self.symbols.name(symbol)) orelse {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return null;
    };
    if (constraint != infer.Constraint.none) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return null;
    }
    if (mode == .explicit_only) {
        try self.addDiagnosticFull(.unknown_type, origin, .{ .symbol = symbol }, null);
        return null;
    }
    const ref = try self.engine.fresh(.none);
    try vars.put(symbol, ref);
    return ref;
}

/// Closes the row, or opens it through a tail that must be an unconstrained type variable.
fn rowWithTail(
    self: *Builder,
    fields: []const infer.FieldRef,
    tail_id: core.NodeId,
    vars: *TypeVars,
    mode: TypeVarMode,
) Error!infer.Ref {
    const tail_ref = (try rowTailRef(self, tail_id, vars, mode)) orelse return self.engine.recordOf(fields);
    return self.engine.openRecordOf(fields, tail_ref);
}

fn variantWithTail(
    self: *Builder,
    fields: []const infer.FieldRef,
    tail_id: core.NodeId,
    vars: *TypeVars,
    mode: TypeVarMode,
) Error!infer.Ref {
    const tail_ref = (try rowTailRef(self, tail_id, vars, mode)) orelse return self.engine.variantOf(fields, infer.no_tail);
    return self.engine.variantOf(fields, tail_ref);
}

fn typeRefForName(
    self: *Builder,
    symbol: symbol_table.SymbolId,
    origin: Atom,
    vars: *TypeVars,
    mode: TypeVarMode,
) Error!infer.Ref {
    if (primForSymbol(symbol)) |prim| return self.engine.concrete(prim);
    if (vars.get(symbol)) |ref| return ref;
    // Resolve lexical type bindings (and type aliases) before falling back to single-letter
    // type variables so a user type named `s` or `t` is never silently shadowed by a type var.
    if (self.resolver.type_bindings.get(symbol)) |named_id| return checkBareNominal(self, named_id, origin);
    if (bindingMayBeType(self, symbol, 0)) {
        _ = try self.resolveBinding(symbol, origin);
        if (self.resolver.type_bindings.get(symbol)) |named_id| return checkBareNominal(self, named_id, origin);
    }
    if (mode == .implicit_allowed) {
        if (typeVarConstraint(self.symbols.name(symbol))) |constraint| {
            const ref = try self.engine.fresh(constraint);
            try vars.put(symbol, ref);
            return ref;
        }
    }
    if (std.mem.eql(u8, self.symbols.name(symbol), "state")) {
        return stateWidgetRef(self, try self.engine.fresh(.none));
    }
    try self.addDiagnosticFull(.unknown_type, origin, .{ .symbol = symbol }, null);
    return self.engine.fresh(.none);
}

fn checkBareNominal(self: *Builder, ty: typed.TypeId, origin: Atom) Error!infer.Ref {
    if (self.types.get(ty) == .named) {
        const nid = self.types.get(ty).named;
        if (self.types.nominalParamCount(nid) > 0) {
            try self.addDiagnostic(.arity_mismatch, origin);
            return self.engine.fresh(.none);
        }
    }
    return self.engine.concrete(ty);
}

/// Resolves the head of a type application (`(pair a b)` or `(mod.pair a b)`) to its nominal id,
/// returning null without emitting diagnostics when the callee does not denote a nominal type.
fn resolveAppliedNominal(self: *Builder, callee_id: core.NodeId, origin: Atom) Error!?type_table.NominalId {
    const callee = self.core_tree.node(callee_id);
    const ty: typed.TypeId = switch (callee.tag) {
        .type_name => blk: {
            const symbol = callee.typeName();
            if (self.resolver.type_bindings.get(symbol)) |found| break :blk found;
            if (bindingMayBeType(self, symbol, 0)) {
                _ = try self.resolveBinding(symbol, origin);
                if (self.resolver.type_bindings.get(symbol)) |found| break :blk found;
            }
            return null;
        },
        .type_member => blk: {
            const access = callee.typeMember();
            break :blk (try resolveModuleType(self, access.receiver, access.member, origin)) orelse return null;
        },
        else => return null,
    };
    return switch (self.types.get(ty)) {
        .named => |nid| nid,
        else => null,
    };
}

/// Resolves a qualified module type reference (`mod.my-type`). Reports a diagnostic and returns
/// null when the receiver is not an imported/std module or the member is not a type.
fn resolveModuleType(
    self: *Builder,
    receiver_id: core.NodeId,
    member: symbol_table.SymbolId,
    origin: Atom,
) Error!?typed.TypeId {
    const receiver = self.core_tree.node(receiver_id);
    if (receiver.tag != .type_name or self.localRef(receiver.typeName()) != null) {
        try self.addDiagnostic(.not_a_type, origin);
        return null;
    }
    const receiver_symbol = receiver.typeName();
    switch (self.env.findQualifiedMember(self.symbols, &self.resolver.bindings, receiver_symbol, member, false)) {
        .found_import => |found| {
            if (found.entry.type_value != .none) return found.entry.type_value;
            try self.addDiagnostic(.not_a_type, origin);
            return null;
        },
        .found_std => |found| {
            if (found.entry.type_value != .none) return found.entry.type_value;
            try self.addDiagnostic(.not_a_type, origin);
            return null;
        },
        .import_failed => return null,
        .missing_member => {
            try self.addDiagnosticFull(.unknown_type, origin, .{ .symbol = member }, null);
            return null;
        },
        .not_a_module, .found_host_collection => {
            try self.addDiagnosticFull(.unknown_type, origin, .{ .symbol = receiver_symbol }, null);
            return null;
        },
    }
}

/// Conservatively determines from syntax and already-known module interfaces whether a local
/// binding can denote a type (without forcing evaluation of unrelated value defs, which could
/// introduce false dependency cycles when a value happens to share a single-letter name with a
/// type variable).
fn bindingMayBeType(self: *const Builder, symbol: symbol_table.SymbolId, depth: u8) bool {
    if (depth >= 16) return false;
    if (self.resolver.type_bindings.contains(symbol)) return true;
    const binding = self.resolver.bindings.get(symbol) orelse return false;
    const info = switch (binding) {
        .local_def => |info| info,
        .module_ref => return false,
    };
    const value = self.core_tree.node(self.core_tree.node(info.binding).binding().value);
    return switch (value.tag) {
        .type_expr => true,
        .name_ref => bindingMayBeType(self, value.nameRef(), depth + 1),
        .field_access => blk: {
            const access = value.fieldAccess();
            const recv = self.core_tree.node(access.receiver);
            if (recv.tag != .name_ref) break :blk false;
            const recv_sym = recv.nameRef();
            break :blk switch (self.env.findQualifiedMember(self.symbols, &self.resolver.bindings, recv_sym, access.member, false)) {
                .found_import => |found| found.entry.type_value != .none,
                .found_std => |found| found.entry.type_value != .none,
                else => false,
            };
        },
        else => false,
    };
}

/// Collects free implicit type variable symbols in a dedicated `type_*` core subtree, sorted
/// alphabetically by name. Excludes primitives and lexical type bindings (including the nominal
/// currently being defined) so self-references never mint spurious type parameters.
pub fn collectImplicitTypeVars(
    self: *const Builder,
    root_id: core.NodeId,
    out: *std.ArrayList(symbol_table.SymbolId),
) Error!void {
    try collectImplicitTypeVarsInner(self, root_id, out);
    const SortCtx = struct {
        symbols: *const symbol_table.Table,
        fn lessThan(ctx: @This(), a: symbol_table.SymbolId, b: symbol_table.SymbolId) bool {
            return std.mem.lessThan(u8, ctx.symbols.name(a), ctx.symbols.name(b));
        }
    };
    std.mem.sort(symbol_table.SymbolId, out.items, SortCtx{ .symbols = self.symbols }, SortCtx.lessThan);
}

fn collectImplicitTypeVarsInner(
    self: *const Builder,
    node_id: core.NodeId,
    out: *std.ArrayList(symbol_table.SymbolId),
) Error!void {
    if (node_id == core.missing_node) return;
    const node = self.core_tree.node(node_id);
    switch (node.tag) {
        .type_name => try maybeAddImplicitVar(self, node.typeName(), false, out),
        .type_optional => try collectImplicitTypeVarsInner(self, node.typeOptionalInner(), out),
        .type_list => try collectImplicitTypeVarsInner(self, node.typeListElem(), out),
        .type_record, .type_table, .type_one_of => {
            const fields = node.typeFields(self.core_tree);
            for (0..fields.count()) |i| {
                try collectImplicitTypeVarsInner(self, fields.get(i).value, out);
            }
            const tail_id = node.rowTail();
            if (tail_id != core.missing_node and self.core_tree.node(tail_id).tag == .type_name) {
                try maybeAddImplicitVar(self, self.core_tree.node(tail_id).typeName(), true, out);
            }
        },
        .type_fn => {
            const tf = node.typeFn(self.core_tree);
            for (tf.params) |param| try collectImplicitTypeVarsInner(self, param, out);
            try collectImplicitTypeVarsInner(self, tf.ret, out);
        },
        .type_apply => {
            for (node.typeApply(self.core_tree).args) |arg| {
                try collectImplicitTypeVarsInner(self, arg, out);
            }
        },
        else => {},
    }
}

fn maybeAddImplicitVar(
    self: *const Builder,
    symbol: symbol_table.SymbolId,
    unconstrained_only: bool,
    out: *std.ArrayList(symbol_table.SymbolId),
) Error!void {
    if (primForSymbol(symbol) != null) return;
    if (self.resolver.type_bindings.contains(symbol) or bindingMayBeType(self, symbol, 0)) return;
    const constraint = typeVarConstraint(self.symbols.name(symbol)) orelse return;
    if (unconstrained_only and constraint != infer.Constraint.none) return;
    if (std.mem.findScalar(symbol_table.SymbolId, out.items, symbol) == null) {
        try out.append(self.allocator, symbol);
    }
}

/// Interns a field name, diagnosing duplicates against the fields built so far.
pub fn fieldNameId(
    self: *Builder,
    fields: []const infer.FieldRef,
    symbol: symbol_table.SymbolId,
    origin: Atom,
) Error!u32 {
    if (symbol == 0) return 0;
    const name_id = try self.types.internName(self.symbols.name(symbol));
    for (fields) |existing| {
        if (existing.name == name_id) {
            try self.addDiagnosticFull(.duplicate_field, origin, .{ .symbol = symbol }, null);
            break;
        }
    }
    return name_id;
}

pub fn primForSymbol(symbol: symbol_table.SymbolId) ?typed.TypeId {
    if (symbol == sym.Symbol.int.value()) return .int;
    if (symbol == sym.Symbol.float.value()) return .float;
    if (symbol == sym.Symbol.decimal.value()) return .decimal;
    if (symbol == sym.Symbol.date.value()) return .date;
    if (symbol == sym.Symbol.time.value()) return .time;
    if (symbol == sym.Symbol.timestamp.value()) return .timestamp;
    if (symbol == sym.Symbol.duration.value()) return .duration;
    if (symbol == sym.Symbol.email.value()) return .email;
    if (symbol == sym.Symbol.url.value()) return .url;
    if (symbol == sym.Symbol.bool.value()) return .bool;
    if (symbol == sym.Symbol.string.value()) return .string;
    if (symbol == sym.Symbol.bytes.value()) return .bytes;
    if (symbol == sym.Symbol.action.value()) return .action;
    if (symbol == sym.Symbol.view.value()) return .view;
    if (symbol == sym.Symbol.chart.value()) return .chart;
    if (symbol == sym.Symbol.void.value()) return .void;
    if (symbol == sym.Symbol.type.value()) return .type;
    return null;
}

/// The variable namespace is exactly what the type printer emits: single letters are
/// unconstrained, num/ord/eq with an optional number carry that constraint.
pub fn typeVarConstraint(name: []const u8) ?infer.Constraint {
    if (name.len == 1 and name[0] >= 'a' and name[0] <= 'z') return infer.Constraint.none;
    const bases = .{
        .{ "num", infer.Constraint.numeric },
        .{ "frac", infer.Constraint.fractional },
        .{ "ord", infer.Constraint.comparable },
        .{ "eq", infer.Constraint.equatable },
        .{ "seq", infer.Constraint.sequenceable },
    };
    inline for (bases) |base| {
        if (std.mem.startsWith(u8, name, base[0])) {
            const rest = name[base[0].len..];
            const numbered = for (rest) |char| {
                if (char < '0' or char > '9') break false;
            } else true;
            if (numbered) return base[1];
        }
    }
    return null;
}
