//! Hindley-Milner inference engine: a mutable unification graph scratch-built per check run.
//! Final types are resolved into the interned type_table at binding and cell boundaries.

const std = @import("std");

const type_table = @import("../runtime/type_table.zig");

pub const TypeId = type_table.TypeId;

/// Handle into the inference graph.
pub const Ref = u32;

pub const UnifyError = error{ Mismatch, Constraint, Arity } || std.mem.Allocator.Error;

pub const Constraint = type_table.Constraint;

/// Where a graph type is being observed:
/// - `generalize`: quantifies every residual variable (def signatures, `type-of`).
/// - `default`: defaults residual constrained variables (numeric -> int, frac -> decimal, seq -> string)
///   while leaving unconstrained variables quantified.
/// - `generalize_fixed`: quantifies only variables already present in `vars` (a def's type scheme)
///   and defaults every other variable and closes every unmapped open tail.
/// - `default_all`: defaults every residual variable (constrained or unconstrained) and closes open tails.
pub const ResolveMode = enum { generalize, default, generalize_fixed, default_all };

pub const RowKind = enum { record, variant };

const max_recursion_depth: u32 = 256;

const Node = union(enum) {
    link: Ref,
    unbound: Constraint,
    concrete: TypeId,
    list: Ref,
    dict: Dict,
    record: Record,
    variant: Record,
    table: Ref,
    func: Func,
    optional: Ref,
    task: Ref,
    widget: Ref,
    face: Ref,
    named_app: NamedApp,
};

const Dict = struct {
    key: Ref,
    value: Ref,
};

const NamedApp = struct {
    nominal: type_table.NominalId,
    args_start: u32,
    args_len: u32,
};

const Func = struct {
    params_start: u32,
    params_len: u32,
    ret: Ref,
    effects: Ref,
};

pub const no_tail: Ref = std.math.maxInt(u32);

const Record = struct {
    fields_start: u32,
    fields_len: u32,
    tail: Ref = no_tail,
};

/// How a collected row ends: closed, or open in an unbound tail variable.
pub const RowTail = union(enum) {
    closed,
    open: Ref,
};

pub const FieldRef = struct {
    name: u32, // type table field name id, 0 means unnamed.
    ref: Ref,
};

const TrailEntry = union(enum) {
    node: struct { ref: Ref, prev: Node },
    dynamic_tail_added: Ref,
    data_tail_added: Ref,
    effect_tail_added: Ref,
};

pub const Snapshot = struct {
    nodes_len: usize,
    param_refs_len: usize,
    field_refs_len: usize,
    trail_len: usize,
};

pub const Engine = struct {
    allocator: std.mem.Allocator,
    types: *type_table.Table,
    nodes: std.ArrayList(Node) = .empty,
    param_refs: std.ArrayList(Ref) = .empty,
    field_refs: std.ArrayList(FieldRef) = .empty,
    dynamic_tails: std.AutoHashMap(Ref, void),
    data_tails: std.AutoHashMap(Ref, void),
    effect_tails: std.AutoHashMap(Ref, void),
    trail: std.ArrayList(TrailEntry) = .empty,
    recording_depth: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, types: *type_table.Table) Engine {
        return .{
            .allocator = allocator,
            .types = types,
            .dynamic_tails = .init(allocator),
            .data_tails = .init(allocator),
            .effect_tails = .init(allocator),
        };
    }

    pub fn deinit(self: *Engine) void {
        self.trail.deinit(self.allocator);
        self.effect_tails.deinit();
        self.dynamic_tails.deinit();
        self.data_tails.deinit();
        self.field_refs.deinit(self.allocator);
        self.param_refs.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn snapshot(self: *Engine) Snapshot {
        self.recording_depth += 1;
        return .{
            .nodes_len = self.nodes.items.len,
            .param_refs_len = self.param_refs.items.len,
            .field_refs_len = self.field_refs.items.len,
            .trail_len = self.trail.items.len,
        };
    }

    pub fn commitSnapshot(self: *Engine, snap: Snapshot) void {
        _ = snap;
        std.debug.assert(self.recording_depth > 0);
        self.recording_depth -= 1;
        if (self.recording_depth == 0) self.trail.clearRetainingCapacity();
    }

    pub fn rollback(self: *Engine, snap: Snapshot) void {
        std.debug.assert(self.recording_depth > 0);
        while (self.trail.items.len > snap.trail_len) {
            switch (self.trail.pop().?) {
                .node => |entry| self.nodes.items[entry.ref] = entry.prev,
                .dynamic_tail_added => |ref| _ = self.dynamic_tails.remove(ref),
                .data_tail_added => |ref| _ = self.data_tails.remove(ref),
                .effect_tail_added => |ref| _ = self.effect_tails.remove(ref),
            }
        }
        self.nodes.shrinkRetainingCapacity(snap.nodes_len);
        self.param_refs.shrinkRetainingCapacity(snap.param_refs_len);
        self.field_refs.shrinkRetainingCapacity(snap.field_refs_len);
        self.recording_depth -= 1;
        if (self.recording_depth == 0) self.trail.clearRetainingCapacity();
    }

    fn setNode(self: *Engine, ref: Ref, next: Node) std.mem.Allocator.Error!void {
        if (self.recording_depth > 0) {
            try self.trail.append(self.allocator, .{ .node = .{ .ref = ref, .prev = self.nodes.items[ref] } });
        }
        self.nodes.items[ref] = next;
    }

    fn markDynamicTail(self: *Engine, ref: Ref) std.mem.Allocator.Error!void {
        const gop = try self.dynamic_tails.getOrPut(ref);
        if (!gop.found_existing and self.recording_depth > 0) {
            self.trail.append(self.allocator, .{ .dynamic_tail_added = ref }) catch |err| {
                _ = self.dynamic_tails.remove(ref);
                return err;
            };
        }
    }

    fn markDataTail(self: *Engine, ref: Ref) std.mem.Allocator.Error!void {
        const gop = try self.data_tails.getOrPut(ref);
        if (!gop.found_existing and self.recording_depth > 0) {
            self.trail.append(self.allocator, .{ .data_tail_added = ref }) catch |err| {
                _ = self.data_tails.remove(ref);
                return err;
            };
        }
    }

    fn markEffectTail(self: *Engine, ref: Ref) std.mem.Allocator.Error!void {
        const gop = try self.effect_tails.getOrPut(ref);
        if (!gop.found_existing and self.recording_depth > 0) {
            self.trail.append(self.allocator, .{ .effect_tail_added = ref }) catch |err| {
                _ = self.effect_tails.remove(ref);
                return err;
            };
        }
    }

    fn add(self: *Engine, node: Node) !Ref {
        const ref: Ref = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, node);
        return ref;
    }

    pub fn fresh(self: *Engine, constraint: Constraint) !Ref {
        return self.add(.{ .unbound = constraint });
    }

    /// A row tail whose columns its data decides: it gains no named column and is never closed
    /// (`bindTail`), and it resolves to `.data`.
    pub fn freshDataTail(self: *Engine) !Ref {
        const ref = try self.freshDynamicTail();
        try self.markDataTail(ref);
        return ref;
    }

    pub fn isDataTail(self: *Engine, ref: Ref) bool {
        return self.data_tails.contains(self.find(ref));
    }

    pub fn freshDynamicTail(self: *Engine) !Ref {
        const ref = try self.fresh(.none);
        try self.markDynamicTail(ref);
        return ref;
    }

    pub fn isDynamicTail(self: *Engine, ref: Ref) bool {
        return self.dynamic_tails.contains(self.find(ref));
    }

    pub fn freshEffectTail(self: *Engine) !Ref {
        const ref = try self.fresh(.none);
        try self.markEffectTail(ref);
        return ref;
    }

    pub fn isEffectTail(self: *Engine, ref: Ref) bool {
        return self.effect_tails.contains(self.find(ref));
    }

    /// Whether `ref` is still an unbound variable with no constraint at all.
    pub fn isUnconstrained(self: *const Engine, ref: Ref) bool {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .unbound => |constraint| constraint.isEmpty(),
            else => false,
        };
    }

    /// Imports an interned `TypeId` into the graph. Invariant: `.concrete` nodes store only
    /// `.prim` or `.named` types; every compound `TypeId` is expanded eagerly into graph nodes so
    /// all downstream accessors see one canonical representation.
    pub fn concrete(self: *Engine, id: TypeId) std.mem.Allocator.Error!Ref {
        return switch (self.types.get(id)) {
            .prim, .named => self.add(.{ .concrete = id }),
            .list, .dict, .table, .optional, .task, .widget, .face, .record, .variant, .func, .named_app, .@"var" => blk: {
                var vars = std.AutoHashMap(u32, Ref).init(self.allocator);
                defer vars.deinit();
                break :blk try self.instantiate(id, &vars);
            },
        };
    }

    pub fn listOf(self: *Engine, elem: Ref) !Ref {
        return self.add(.{ .list = elem });
    }

    pub fn dictOf(self: *Engine, key: Ref, value: Ref) !Ref {
        return self.add(.{ .dict = .{ .key = key, .value = value } });
    }

    pub fn tableOf(self: *Engine, row: Ref) !Ref {
        return self.add(.{ .table = row });
    }

    pub fn optionalOf(self: *Engine, inner: Ref) !Ref {
        return self.add(.{ .optional = inner });
    }

    pub fn taskOf(self: *Engine, result: Ref) !Ref {
        return self.add(.{ .task = result });
    }

    pub fn widgetOf(self: *Engine, row: Ref) !Ref {
        return self.add(.{ .widget = row });
    }

    pub fn faceOf(self: *Engine, elem: Ref) !Ref {
        return self.add(.{ .face = elem });
    }

    pub fn namedAppOf(self: *Engine, nominal: type_table.NominalId, args: []const Ref) !Ref {
        const start: u32 = @intCast(self.param_refs.items.len);
        try self.param_refs.appendSlice(self.allocator, args);
        return self.add(.{ .named_app = .{
            .nominal = nominal,
            .args_start = start,
            .args_len = @intCast(args.len),
        } });
    }

    pub fn peekNamedApp(self: *const Engine, ref: Ref) ?struct { nominal: type_table.NominalId, args: []const Ref } {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .named_app => |app| .{
                .nominal = app.nominal,
                .args = self.param_refs.items[app.args_start..][0..app.args_len],
            },
            else => null,
        };
    }

    /// True when `ref` resolves to a nominal type (`.concrete(.named)` or `.named_app`).
    pub fn isNominal(self: *const Engine, ref: Ref) bool {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .concrete => |id| self.types.get(id) == .named,
            .named_app => true,
            else => false,
        };
    }

    /// Returns the `NominalId` when `ref` resolves to a nominal type, or null otherwise.
    pub fn nominalId(self: *const Engine, ref: Ref) ?type_table.NominalId {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .concrete => |id| switch (self.types.get(id)) {
                .named => |nid| nid,
                else => null,
            },
            .named_app => |app| app.nominal,
            else => null,
        };
    }

    /// Unfolds one nominal layer (`.concrete(.named)` or `.named_app`) into its instantiated
    /// body `Ref`, returning null when `ref` is not a nominal or has no body yet.
    pub fn unfoldNominal(self: *Engine, ref: Ref) UnifyError!?Ref {
        return switch (self.nodes.items[self.find(ref)]) {
            .concrete => |id| try self.unfoldNamed(id),
            .named_app => |app| blk: {
                const args = try self.allocator.dupe(Ref, self.param_refs.items[app.args_start..][0..app.args_len]);
                defer self.allocator.free(args);
                break :blk try self.unfoldNamedApp(app.nominal, args);
            },
            else => null,
        };
    }

    /// Unfolds nominal layers repeatedly until a non-nominal `Ref` is reached (depth-bounded).
    /// Returns null if `ref` is not nominal or fails to unfold.
    pub fn unfoldNominalDeep(self: *Engine, ref: Ref) UnifyError!?Ref {
        var current = ref;
        var depth: u32 = 0;
        var unfolded_any = false;
        while (depth < 32) : (depth += 1) {
            const next = (try self.unfoldNominal(current)) orelse break;
            current = next;
            unfolded_any = true;
        }
        return if (unfolded_any) current else null;
    }

    /// Unfolds an instantiated nominal application `(N arg0 ...)` into the inference graph by
    /// instantiating `N`'s template body and unifying its type parameters `0..args.len` with `args`.
    pub fn unfoldNamedApp(self: *Engine, nominal: type_table.NominalId, args: []const Ref) UnifyError!?Ref {
        const body = self.types.nominalBody(nominal);
        if (body == .none) return null;
        var vars = std.AutoHashMap(u32, Ref).init(self.allocator);
        defer vars.deinit();
        const expanded = try self.instantiate(body, &vars);
        for (args, 0..) |arg_ref, index| {
            if (vars.get(@intCast(index))) |param_ref| {
                try self.unify(param_ref, arg_ref);
            }
        }
        return expanded;
    }

    /// The spec-row ref when the root is a widget, without forcing resolution.
    pub fn widgetRow(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .widget => |row| row,
            else => null,
        };
    }

    /// The inner ref when the root is an optional, without forcing resolution.
    pub fn optionalInner(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .optional => |inner| inner,
            else => null,
        };
    }

    /// The param refs when the root is a function shape.
    pub fn funcParamRefs(self: *const Engine, ref: Ref) ?[]const Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .func => |func| self.param_refs.items[func.params_start..][0..func.params_len],
            else => null,
        };
    }

    /// The parameter count and result when the root is a function shape.
    pub fn funcArityAndResult(self: *const Engine, ref: Ref) ?struct { params: usize, ret: Ref } {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .func => |func| .{ .params = func.params_len, .ret = func.ret },
            else => null,
        };
    }

    pub fn tableRow(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .table => |row| row,
            else => null,
        };
    }

    /// The result ref when the root is a task shape.
    pub fn taskResult(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .task => |result| result,
            else => null,
        };
    }

    pub fn faceInner(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .face => |elem| elem,
            else => null,
        };
    }

    pub fn funcReturnFace(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .func => |f| self.faceInner(f.ret),
            else => null,
        };
    }

    pub fn recordOf(self: *Engine, fields: []const FieldRef) !Ref {
        return self.openRecordOf(fields, no_tail);
    }

    pub fn openRecordOf(self: *Engine, fields: []const FieldRef, tail: Ref) !Ref {
        const start: u32 = @intCast(self.field_refs.items.len);
        try self.field_refs.appendSlice(self.allocator, fields);
        return self.add(.{ .record = .{
            .fields_start = start,
            .fields_len = @intCast(fields.len),
            .tail = tail,
        } });
    }

    pub fn variantOf(self: *Engine, fields: []const FieldRef, tail: Ref) !Ref {
        const start: u32 = @intCast(self.field_refs.items.len);
        try self.field_refs.appendSlice(self.allocator, fields);
        return self.add(.{ .variant = .{
            .fields_start = start,
            .fields_len = @intCast(fields.len),
            .tail = tail,
        } });
    }

    /// Appends the record row's fields in written order, following the tail chain, and reports how
    /// the row ends. Returns null when the ref is not a record.
    pub fn collectRow(
        self: *Engine,
        ref: Ref,
        out: *std.ArrayList(FieldRef),
    ) std.mem.Allocator.Error!?RowTail {
        return self.collectRowOf(.record, ref, out);
    }

    pub fn collectRowOf(
        self: *Engine,
        kind: RowKind,
        ref: Ref,
        out: *std.ArrayList(FieldRef),
    ) std.mem.Allocator.Error!?RowTail {
        var current = self.find(ref);
        var steps: u32 = 0;
        while (steps < max_recursion_depth) : (steps += 1) {
            switch (self.nodes.items[current]) {
                .record => |rec| {
                    if (kind != .record) return null;
                    try out.appendSlice(
                        self.allocator,
                        self.field_refs.items[rec.fields_start..][0..rec.fields_len],
                    );
                    if (rec.tail == no_tail) return .closed;
                    current = self.find(rec.tail);
                },
                .variant => |rec| {
                    if (kind != .variant) return null;
                    try out.appendSlice(
                        self.allocator,
                        self.field_refs.items[rec.fields_start..][0..rec.fields_len],
                    );
                    if (rec.tail == no_tail) return .closed;
                    current = self.find(rec.tail);
                },
                .unbound => return .{ .open = current },
                .concrete, .named_app => {
                    const expanded = (self.unfoldNominal(current) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return null,
                    }) orelse return null;
                    current = self.find(expanded);
                },
                else => return null,
            }
        }
        return null;
    }

    pub fn funcOf(self: *Engine, params: []const Ref, ret: Ref) !Ref {
        return self.funcWith(params, ret, try self.freshEffects());
    }

    pub fn funcWith(self: *Engine, params: []const Ref, ret: Ref, effects: Ref) !Ref {
        const start: u32 = @intCast(self.param_refs.items.len);
        try self.param_refs.appendSlice(self.allocator, params);
        return self.add(.{ .func = .{
            .params_start = start,
            .params_len = @intCast(params.len),
            .ret = ret,
            .effects = effects,
        } });
    }

    /// A fresh open effect row: no entries yet, extensible through its tail.
    pub fn freshEffects(self: *Engine) !Ref {
        return self.openRecordOf(&.{}, try self.freshEffectTail());
    }

    fn isErrRoot(self: *Engine, root: Ref) bool {
        return switch (self.nodes.items[root]) {
            .concrete => |id| id == .err,
            else => false,
        };
    }

    pub fn find(self: *Engine, ref: Ref) Ref {
        var current = ref;
        while (self.nodes.items[current] == .link) {
            const parent = self.nodes.items[current].link;
            if (self.recording_depth == 0) {
                const grandparent = if (self.nodes.items[parent] == .link) self.nodes.items[parent].link else parent;
                self.nodes.items[current] = .{ .link = grandparent };
            }
            current = parent;
        }
        return current;
    }

    fn funcParams(self: *const Engine, func: Func) []const Ref {
        return self.param_refs.items[func.params_start..][0..func.params_len];
    }

    pub fn recordFields(self: *const Engine, ref: Ref) ?[]const FieldRef {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .record => |rec| self.field_refs.items[rec.fields_start..][0..rec.fields_len],
            else => null,
        };
    }

    pub fn listElem(self: *const Engine, ref: Ref) ?Ref {
        return switch (self.nodes.items[self.findConst(ref)]) {
            .list => |elem| elem,
            else => null,
        };
    }

    fn findConst(self: *const Engine, ref: Ref) Ref {
        var current = ref;
        while (self.nodes.items[current] == .link) current = self.nodes.items[current].link;
        return current;
    }

    pub fn unify(self: *Engine, a_ref: Ref, b_ref: Ref) UnifyError!void {
        return self.unifyDepth(a_ref, b_ref, 0);
    }

    /// Speculative unification: commits on success, or atomically rolls back every graph and
    /// tail-map mutation on failure so failed probes never pollute the inference graph.
    pub fn tryUnify(self: *Engine, a_ref: Ref, b_ref: Ref) std.mem.Allocator.Error!bool {
        const snap = self.snapshot();
        self.unifyDepth(a_ref, b_ref, 0) catch |err| switch (err) {
            error.OutOfMemory => {
                self.rollback(snap);
                return error.OutOfMemory;
            },
            error.Mismatch, error.Constraint, error.Arity => {
                self.rollback(snap);
                return false;
            },
        };
        self.commitSnapshot(snap);
        return true;
    }

    fn unifyDepth(self: *Engine, a_ref: Ref, b_ref: Ref, depth: u32) UnifyError!void {
        if (depth >= max_recursion_depth) return error.Mismatch;
        const a = self.find(a_ref);
        const b = self.find(b_ref);
        if (a == b) return;

        // A checked error absorbs: it unifies with anything, and an unbound side links into it
        // so downstream unifications absorb too instead of cascading fresh diagnostics.
        if (self.isErrRoot(a)) {
            if (self.nodes.items[b] == .unbound) try self.setNode(b, .{ .link = a });
            return;
        }
        if (self.isErrRoot(b)) {
            if (self.nodes.items[a] == .unbound) try self.setNode(a, .{ .link = b });
            return;
        }

        switch (self.nodes.items[a]) {
            .link => unreachable,
            .unbound => |a_constraint| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound => |b_constraint| {
                    const merged = Constraint.merge(a_constraint, b_constraint);
                    // seq (string|list) and num (int|float|decimal) are disjoint, so a variable
                    // asked to be both is unsatisfiable: reject now rather than defaulting later.
                    if (merged.seq and merged.num) return error.Constraint;
                    const dynamic_tail = self.dynamic_tails.contains(a) or self.dynamic_tails.contains(b);
                    const data_tail = self.data_tails.contains(a) or self.data_tails.contains(b);
                    const effect_tail = self.effect_tails.contains(a) or self.effect_tails.contains(b);
                    try self.setNode(b, .{ .unbound = merged });
                    try self.setNode(a, .{ .link = b });
                    if (dynamic_tail) try self.markDynamicTail(b);
                    if (data_tail) try self.markDataTail(b);
                    if (effect_tail) try self.markEffectTail(b);
                },
                .concrete => |id| {
                    if (!self.types.entails(a_constraint, id)) return error.Constraint;
                    try self.setNode(a, .{ .link = b });
                },
                // A list is equatable/orderable through its element and is itself a sequence; the
                // eq/ord obligations flow to the element, while seq is satisfied by being a list (it
                // does not flow down). Never numeric.
                .list => |b_inner| {
                    if (a_constraint.num) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    const child: Constraint = .{ .eq = a_constraint.eq, .ord = a_constraint.ord };
                    if (!child.isEmpty()) try self.unifyDepth(b_inner, try self.fresh(child), depth + 1);
                    try self.linkAcyclic(a, b);
                },
                .dict => |b_dict| {
                    if (a_constraint.num or a_constraint.ord or a_constraint.seq) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    if (a_constraint.eq) {
                        try self.unifyDepth(b_dict.key, try self.fresh(.equatable), depth + 1);
                        try self.unifyDepth(b_dict.value, try self.fresh(.equatable), depth + 1);
                    }
                    try self.linkAcyclic(a, b);
                },
                // An optional is equatable/orderable through its inner type, but is not a sequence.
                .optional => |b_inner| {
                    if (a_constraint.num or a_constraint.seq) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    const child: Constraint = .{ .eq = a_constraint.eq, .ord = a_constraint.ord };
                    if (!child.isEmpty()) try self.unifyDepth(b_inner, try self.fresh(child), depth + 1);
                    try self.linkAcyclic(a, b);
                },
                // A table is a sequence of records. Equality flows through its row; the sequence
                // obligation is satisfied by the table itself and does not flow into the record.
                .table => |b_row| {
                    if (a_constraint.num or a_constraint.ord) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    if (a_constraint.eq) try self.unifyDepth(b_row, try self.fresh(.equatable), depth + 1);
                    try self.linkAcyclic(a, b);
                },
                // Records and variants are equatable when every field is; the eq obligation
                // flows to every field along the row chain. Never ordered or seq.
                .record, .variant => {
                    if (a_constraint.num or a_constraint.ord or a_constraint.seq) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    if (a_constraint.eq) {
                        const kind: RowKind = if (self.nodes.items[b] == .record) .record else .variant;
                        var fields: std.ArrayList(FieldRef) = .empty;
                        defer fields.deinit(self.allocator);
                        const tail = (try self.collectRowOf(kind, b, &fields)) orelse return error.Mismatch;
                        for (fields.items) |field| {
                            try self.unifyDepth(field.ref, try self.fresh(.equatable), depth + 1);
                        }
                        if (tail == .open) {
                            try self.unifyDepth(tail.open, try self.fresh(.equatable), depth + 1);
                        }
                    }
                    try self.linkAcyclic(a, b);
                },
                .func => {
                    if (!a_constraint.isEmpty()) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    try self.setNode(a, .{ .link = b });
                },
                // A task is an opaque brand over its result: it satisfies no built-in class.
                .task, .widget, .face => {
                    if (!a_constraint.isEmpty()) return error.Constraint;
                    if (self.occursIn(a, b)) return error.Mismatch;
                    try self.setNode(a, .{ .link = b });
                },
                .named_app => |b_app| {
                    if (self.occursIn(a, b)) return error.Mismatch;
                    if (!a_constraint.isEmpty()) {
                        const args = try self.allocator.dupe(Ref, self.param_refs.items[b_app.args_start..][0..b_app.args_len]);
                        defer self.allocator.free(args);
                        var visited: [64]type_table.NominalId = undefined;
                        var visited_len: usize = 0;
                        try self.entailsNamedApp(a_constraint, b_app.nominal, args, &visited, &visited_len, depth + 1);
                    }
                    try self.linkAcyclic(a, b);
                },
            },
            .concrete => |a_id| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound => return self.unifyDepth(b, a, depth + 1),
                .concrete => |b_id| if (a_id != b_id) return error.Mismatch,
                .named_app, .list, .dict, .record, .variant, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .named_app => |a_app| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete => return self.unifyDepth(b, a, depth + 1),
                .named_app => |b_app| {
                    if (a_app.nominal != b_app.nominal) return error.Mismatch;
                    if (a_app.args_len != b_app.args_len) return error.Arity;
                    for (0..a_app.args_len) |index| {
                        try self.unifyDepth(
                            self.param_refs.items[a_app.args_start + index],
                            self.param_refs.items[b_app.args_start + index],
                            depth + 1,
                        );
                    }
                },
                .list, .dict, .record, .variant, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .list => |a_elem| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .list => |b_elem| try self.unifyDepth(a_elem, b_elem, depth + 1),
                .dict, .record, .variant, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .dict => |a_dict| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .dict => |b_dict| {
                    try self.unifyDepth(a_dict.key, b_dict.key, depth + 1);
                    try self.unifyDepth(a_dict.value, b_dict.value, depth + 1);
                },
                .list, .record, .variant, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .table => |a_row| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .table => |b_row| try self.unifyDepth(a_row, b_row, depth + 1),
                .list, .dict, .record, .variant, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .record => switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .record => return self.unifyRows(.record, a, b, depth + 1),
                .list, .dict, .variant, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .variant => switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .variant => return self.unifyRows(.variant, a, b, depth + 1),
                .list, .dict, .record, .table, .func, .optional, .task, .widget, .face => return error.Mismatch,
            },
            .optional => |a_inner| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .optional => |b_inner| try self.unifyDepth(a_inner, b_inner, depth + 1),
                .list, .dict, .record, .variant, .table, .func, .task, .widget, .face => return error.Mismatch,
            },
            // A task unifies with a task by unifying their result types.
            .task => |a_inner| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .task => |b_inner| try self.unifyDepth(a_inner, b_inner, depth + 1),
                .list, .dict, .record, .variant, .table, .func, .optional, .widget, .face => return error.Mismatch,
            },
            // A widget unifies with a widget by unifying their element types.
            .widget => |a_inner| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .widget => |b_inner| try self.unifyDepth(a_inner, b_inner, depth + 1),
                .list, .dict, .record, .variant, .table, .func, .optional, .task, .face => return error.Mismatch,
            },
            // A face unifies with a face by unifying their target value types.
            .face => |a_inner| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .face => |b_inner| try self.unifyDepth(a_inner, b_inner, depth + 1),
                .list, .dict, .record, .variant, .table, .func, .optional, .task, .widget => return error.Mismatch,
            },
            .func => |a_func| switch (self.nodes.items[b]) {
                .link => unreachable,
                .unbound, .concrete, .named_app => return self.unifyDepth(b, a, depth + 1),
                .list, .dict, .record, .variant, .table, .optional, .task, .widget, .face => return error.Mismatch,
                .func => |b_func| {
                    if (a_func.params_len != b_func.params_len) return error.Arity;
                    for (0..a_func.params_len) |index| {
                        try self.unifyDepth(
                            self.param_refs.items[a_func.params_start + index],
                            self.param_refs.items[b_func.params_start + index],
                            depth + 1,
                        );
                    }
                    try self.unifyDepth(a_func.ret, b_func.ret, depth + 1);
                    try self.unifyDepth(a_func.effects, b_func.effects, depth + 1);
                },
            },
        }
    }

    fn linkAcyclic(self: *Engine, a_ref: Ref, b_ref: Ref) UnifyError!void {
        const a_root = self.find(a_ref);
        const b_root = self.find(b_ref);
        if (a_root == b_root) return;
        if (self.occursIn(a_root, b_root)) return error.Mismatch;
        try self.setNode(a_root, .{ .link = b_root });
    }

    /// Scoped-labels row unification: named labels match the leftmost unmatched occurrence
    /// on the other side (so distinct labels commute and duplicates keep relative order),
    /// positional fields share the empty label and therefore stay ordered. Fields missing
    /// from one side flow into the other side's tail; rows never reorder in place, so each
    /// node keeps its written field order.
    fn unifyRows(self: *Engine, kind: RowKind, a: Ref, b: Ref, depth: u32) UnifyError!void {
        var a_fields: std.ArrayList(FieldRef) = .empty;
        defer a_fields.deinit(self.allocator);
        var b_fields: std.ArrayList(FieldRef) = .empty;
        defer b_fields.deinit(self.allocator);
        const a_tail = (try self.collectRowOf(kind, a, &a_fields)) orelse return error.Mismatch;
        const b_tail = (try self.collectRowOf(kind, b, &b_fields)) orelse return error.Mismatch;

        if (a_tail == .closed and b_tail == .closed and a_fields.items.len != b_fields.items.len) {
            return error.Mismatch;
        }

        const matched = try self.allocator.alloc(bool, b_fields.items.len);
        defer self.allocator.free(matched);
        @memset(matched, false);

        var extra_a: std.ArrayList(FieldRef) = .empty;
        defer extra_a.deinit(self.allocator);
        for (a_fields.items) |a_field| {
            const found = for (b_fields.items, 0..) |b_field, j| {
                if (!matched[j] and b_field.name == a_field.name) break j;
            } else null;
            if (found) |j| {
                matched[j] = true;
                try self.unifyDepth(a_field.ref, b_fields.items[j].ref, depth + 1);
            } else {
                try extra_a.append(self.allocator, a_field);
            }
        }
        var extra_b: std.ArrayList(FieldRef) = .empty;
        defer extra_b.deinit(self.allocator);
        for (b_fields.items, 0..) |b_field, j| {
            if (!matched[j]) try extra_b.append(self.allocator, b_field);
        }

        switch (a_tail) {
            .closed => switch (b_tail) {
                .closed => if (extra_a.items.len != 0 or extra_b.items.len != 0) {
                    return error.Mismatch;
                },
                .open => |tb_orig| {
                    const tb = self.find(tb_orig);
                    if (extra_b.items.len != 0) return error.Mismatch;
                    try self.bindTail(kind, tb, extra_a.items, no_tail, depth + 1);
                },
            },
            .open => |ta_orig| switch (b_tail) {
                .closed => {
                    const ta = self.find(ta_orig);
                    if (extra_a.items.len != 0) return error.Mismatch;
                    try self.bindTail(kind, ta, extra_b.items, no_tail, depth + 1);
                },
                .open => |tb_orig| {
                    const ta = self.find(ta_orig);
                    const tb = self.find(tb_orig);
                    if (ta == tb) {
                        if (extra_a.items.len != 0 or extra_b.items.len != 0) {
                            return error.Mismatch;
                        }
                        return;
                    }
                    if (extra_a.items.len == 0 and extra_b.items.len == 0) {
                        return self.unifyDepth(ta, tb, depth + 1);
                    }
                    const shared = if (self.isDataTail(ta) or self.isDataTail(tb))
                        try self.freshDataTail()
                    else if (self.isDynamicTail(ta) or self.isDynamicTail(tb))
                        try self.freshDynamicTail()
                    else if (self.isEffectTail(ta) or self.isEffectTail(tb))
                        try self.freshEffectTail()
                    else
                        try self.fresh(.none);
                    try self.bindTail(kind, ta, extra_b.items, shared, depth + 1);
                    try self.bindTail(kind, tb, extra_a.items, shared, depth + 1);
                },
            },
        }
    }

    fn bindTail(self: *Engine, kind: RowKind, tail: Ref, fields: []const FieldRef, rest: Ref, depth: u32) UnifyError!void {
        // A row whose columns come from data gains no named column and is never closed: either
        // would claim columns the data may not have (check.zig reports it as untyped_columns).
        if (self.isDataTail(tail) and (fields.len > 0 or rest == no_tail)) return error.Mismatch;
        const row = switch (kind) {
            .record => try self.openRecordOf(fields, rest),
            .variant => try self.variantOf(fields, rest),
        };
        try self.unifyDepth(tail, row, depth + 1);
    }

    /// Unfolds a `.named` type to its body when it meets a structural type in unification or row
    /// collection; `.prim` stays opaque (returns null).
    fn entailsNamedApp(
        self: *Engine,
        c: Constraint,
        nominal: type_table.NominalId,
        args: []const Ref,
        visited: *[64]type_table.NominalId,
        visited_len: *usize,
        depth: u32,
    ) UnifyError!void {
        if (c.isEmpty()) return;
        for (visited[0..visited_len.*]) |seen| {
            if (seen == nominal) return;
        }
        const body = self.types.nominalBody(nominal);
        if (body == .none) return error.Constraint;
        if (visited_len.* == visited.len) return;
        visited[visited_len.*] = nominal;
        visited_len.* += 1;
        defer visited_len.* -= 1;
        try self.entailsTemplateType(c, body, args, visited, visited_len, depth);
    }

    fn entailsTemplateType(
        self: *Engine,
        c: Constraint,
        ty: TypeId,
        args: []const Ref,
        visited: *[64]type_table.NominalId,
        visited_len: *usize,
        depth: u32,
    ) UnifyError!void {
        if (c.isEmpty()) return;
        if (depth >= max_recursion_depth) return error.Constraint;
        if (c.seq) {
            const ok = switch (self.types.get(ty)) {
                .prim => |p| p == .string,
                .list, .table => true,
                .@"var" => |v| blk: {
                    if (v.index < args.len) {
                        try self.unifyDepth(args[v.index], try self.fresh(.sequenceable), depth + 1);
                    }
                    break :blk true;
                },
                else => self.types.entails(.sequenceable, ty),
            };
            if (!ok) return error.Constraint;
            const rest: Constraint = .{ .num = c.num, .eq = c.eq, .ord = c.ord, .frac = c.frac };
            return self.entailsTemplateType(rest, ty, args, visited, visited_len, depth + 1);
        }
        switch (self.types.get(ty)) {
            .prim => if (!self.types.entails(c, ty)) return error.Constraint,
            .@"var" => |v| {
                if (v.index < args.len) {
                    try self.unifyDepth(args[v.index], try self.fresh(c), depth + 1);
                }
            },
            .list, .optional => |inner| {
                if (c.num) return error.Constraint;
                const child: Constraint = .{ .eq = c.eq, .ord = c.ord };
                try self.entailsTemplateType(child, inner, args, visited, visited_len, depth + 1);
            },
            .table => |row| {
                if (c.num or c.ord) return error.Constraint;
                if (c.eq) try self.entailsTemplateType(.equatable, row, args, visited, visited_len, depth + 1);
            },
            .dict => |d| {
                if (c.num or c.ord) return error.Constraint;
                if (c.eq) {
                    try self.entailsTemplateType(.equatable, d.key, args, visited, visited_len, depth + 1);
                    try self.entailsTemplateType(.equatable, d.value, args, visited, visited_len, depth + 1);
                }
            },
            .record, .variant => |rec| {
                if (c.num or c.ord) return error.Constraint;
                if (c.eq) {
                    for (rec.fields) |field| {
                        try self.entailsTemplateType(.equatable, field.ty, args, visited, visited_len, depth + 1);
                    }
                }
            },
            .named => |nid| try self.entailsNamedApp(c, nid, &.{}, visited, visited_len, depth + 1),
            .named_app => |app| {
                var vars = std.AutoHashMap(u32, Ref).init(self.allocator);
                defer vars.deinit();
                for (args, 0..) |arg, idx| {
                    try vars.put(@intCast(idx), arg);
                }
                var inner_args: std.ArrayList(Ref) = .empty;
                defer inner_args.deinit(self.allocator);
                for (app.args) |arg_ty| {
                    try inner_args.append(self.allocator, try self.instantiate(arg_ty, &vars));
                }
                try self.entailsNamedApp(c, app.nominal, inner_args.items, visited, visited_len, depth + 1);
            },
            .func, .task, .widget, .face => return error.Constraint,
        }
    }

    fn unfoldNamed(self: *Engine, id: TypeId) std.mem.Allocator.Error!?Ref {
        return switch (self.types.get(id)) {
            .named => |nid| blk: {
                const body = self.types.nominalBody(nid);
                if (body == .none) return null;
                var vars = std.AutoHashMap(u32, Ref).init(self.allocator);
                defer vars.deinit();
                break :blk try self.instantiate(body, &vars);
            },
            else => null,
        };
    }

    pub fn occursIn(self: *Engine, needle: Ref, haystack: Ref) bool {
        return self.occursInDepth(needle, haystack, 0);
    }

    fn occursInDepth(self: *Engine, needle: Ref, haystack: Ref, depth: u32) bool {
        if (depth >= max_recursion_depth) return true;
        const root = self.find(haystack);
        if (root == needle) return true;
        return switch (self.nodes.items[root]) {
            .list, .table, .optional, .task, .widget, .face => |elem| self.occursInDepth(needle, elem, depth + 1),
            .dict => |d| self.occursInDepth(needle, d.key, depth + 1) or self.occursInDepth(needle, d.value, depth + 1),
            .record, .variant => |rec| {
                for (self.field_refs.items[rec.fields_start..][0..rec.fields_len]) |field| {
                    if (self.occursInDepth(needle, field.ref, depth + 1)) return true;
                }
                if (rec.tail != no_tail) return self.occursInDepth(needle, rec.tail, depth + 1);
                return false;
            },
            .func => |func| {
                for (self.funcParams(func)) |param| {
                    if (self.occursInDepth(needle, param, depth + 1)) return true;
                }
                if (self.occursInDepth(needle, func.effects, depth + 1)) return true;
                return self.occursInDepth(needle, func.ret, depth + 1);
            },
            .named_app => |app| {
                for (0..app.args_len) |index| {
                    if (self.occursInDepth(needle, self.param_refs.items[app.args_start + index], depth + 1)) return true;
                }
                return false;
            },
            else => false,
        };
    }

    /// Imports an interned type into the inference graph; interned vars become fresh
    /// variables, shared via vars so the same var instantiates once.
    pub fn instantiate(self: *Engine, id: TypeId, vars: *std.AutoHashMap(u32, Ref)) std.mem.Allocator.Error!Ref {
        return switch (self.types.get(id)) {
            .prim, .named => self.concrete(id),
            .named_app => |app| {
                var args: std.ArrayList(Ref) = .empty;
                defer args.deinit(self.allocator);
                for (app.args) |arg| {
                    try args.append(self.allocator, try self.instantiate(arg, vars));
                }
                return self.namedAppOf(app.nominal, args.items);
            },
            .list => |elem| self.listOf(try self.instantiate(elem, vars)),
            .dict => |d| self.dictOf(try self.instantiate(d.key, vars), try self.instantiate(d.value, vars)),
            .table => |row| self.tableOf(try self.instantiate(row, vars)),
            .optional => |inner| self.optionalOf(try self.instantiate(inner, vars)),
            .task => |result| self.taskOf(try self.instantiate(result, vars)),
            .widget => |elem| self.widgetOf(try self.instantiate(elem, vars)),
            .face => |elem| self.faceOf(try self.instantiate(elem, vars)),
            .record => |rec| {
                var refs: std.ArrayList(FieldRef) = .empty;
                defer refs.deinit(self.allocator);
                for (rec.fields) |field| {
                    try refs.append(self.allocator, .{
                        .name = field.name,
                        .ref = try self.instantiate(field.ty, vars),
                    });
                }
                const tail = if (rec.tail == .none)
                    no_tail
                else if (rec.tail == .data)
                    try self.freshDataTail()
                else if (rec.tail == .dynamic)
                    try self.freshDynamicTail()
                else
                    try self.instantiate(rec.tail, vars);
                return self.openRecordOf(refs.items, tail);
            },
            .variant => |rec| {
                var refs: std.ArrayList(FieldRef) = .empty;
                defer refs.deinit(self.allocator);
                for (rec.fields) |field| {
                    try refs.append(self.allocator, .{
                        .name = field.name,
                        .ref = try self.instantiate(field.ty, vars),
                    });
                }
                const tail = if (rec.tail == .none) no_tail else try self.instantiate(rec.tail, vars);
                return self.variantOf(refs.items, tail);
            },
            .@"var" => |v| {
                const entry = try vars.getOrPut(v.index);
                if (!entry.found_existing) entry.value_ptr.* = try self.fresh(v.constraint);
                return entry.value_ptr.*;
            },
            .func => |func| {
                var params: std.ArrayList(Ref) = .empty;
                defer params.deinit(self.allocator);
                for (func.params) |param| {
                    try params.append(self.allocator, try self.instantiate(param, vars));
                }
                const ret = try self.instantiate(func.ret, vars);
                const effects = try self.instantiateEffects(func.effects, vars);
                return self.funcWith(params.items, ret, effects);
            },
        };
    }

    /// Effect rows instantiate open even when interned closed: rows are descriptive upper
    /// bounds, and an open latent row lets a callee merge into any ambient row.
    fn instantiateEffects(
        self: *Engine,
        id: TypeId,
        vars: *std.AutoHashMap(u32, Ref),
    ) std.mem.Allocator.Error!Ref {
        if (id == .none) return self.freshEffects();
        return switch (self.types.get(id)) {
            .record => |rec| {
                var refs: std.ArrayList(FieldRef) = .empty;
                defer refs.deinit(self.allocator);
                for (rec.fields) |field| {
                    // An erased operation signature (.none, as observable types carry) means the
                    // signature is unconstrained: instantiate it as a fresh var so it unifies with
                    // whatever a perform or handler supplies. This is how a native's parsed scheme,
                    // stored in observable form, recovers a usable effect row.
                    try refs.append(self.allocator, .{
                        .name = field.name,
                        .ref = if (field.ty == .none)
                            try self.fresh(.none)
                        else
                            try self.instantiate(field.ty, vars),
                    });
                }
                const tail = if (rec.tail == .none)
                    try self.freshEffectTail()
                else blk: {
                    const inst_tail = try self.instantiate(rec.tail, vars);
                    try self.markEffectTail(self.find(inst_tail));
                    break :blk inst_tail;
                };
                return self.openRecordOf(refs.items, tail);
            },
            else => self.freshEffects(),
        };
    }

    /// The type of a value at a non-generalized site. A variable nested inside a type
    /// constructor (the element of an empty list, the payload of `null`) is a type no value
    /// has, and takes the `default_all` filler. A bare unconstrained variable is the type of a
    /// value that exists but that nothing determined (a reply no declaration typed); it stays a
    /// variable so lowering reports it instead of compiling a guess.
    pub fn resolveValue(self: *Engine, ref: Ref, vars: *std.AutoHashMap(Ref, u32)) std.mem.Allocator.Error!TypeId {
        const root = self.find(ref);
        switch (self.nodes.items[root]) {
            .unbound => |constraint| if (constraint.isEmpty()) {
                const entry = try vars.getOrPut(root);
                if (!entry.found_existing) entry.value_ptr.* = @intCast(vars.count() - 1);
                return self.types.intern(.{ .@"var" = .{
                    .index = @intCast(entry.value_ptr.*),
                    .constraint = constraint,
                } });
            },
            else => {},
        }
        return self.resolve(ref, vars, .default_all);
    }

    /// Resolves a graph type to an interned one. Unbound variables generalize to interned
    /// vars numbered via vars, except that in default mode residual constrained variables
    /// become int (decimal when fractional).
    pub fn resolve(self: *Engine, ref: Ref, vars: *std.AutoHashMap(Ref, u32), mode: ResolveMode) std.mem.Allocator.Error!TypeId {
        if (mode == .generalize) {
            var tail_counts = std.AutoHashMap(Ref, u32).init(self.allocator);
            defer tail_counts.deinit();
            try self.countEffectTails(ref, &tail_counts, 0);
            return self.resolveDepth(ref, vars, mode, &tail_counts, 0);
        }
        return self.resolveDepth(ref, vars, mode, null, 0);
    }

    pub fn resolveTableRow(self: *Engine, ref: Ref, vars: *std.AutoHashMap(Ref, u32), mode: ResolveMode) std.mem.Allocator.Error!TypeId {
        if (mode == .generalize) {
            var tail_counts = std.AutoHashMap(Ref, u32).init(self.allocator);
            defer tail_counts.deinit();
            try self.countEffectTails(ref, &tail_counts, 0);
            return self.resolveTableRowDepth(ref, vars, mode, &tail_counts, 0);
        }
        return self.resolveTableRowDepth(ref, vars, mode, null, 0);
    }

    fn resolveTableRowDepth(
        self: *Engine,
        ref: Ref,
        vars: *std.AutoHashMap(Ref, u32),
        mode: ResolveMode,
        tail_counts: ?*const std.AutoHashMap(Ref, u32),
        depth: u32,
    ) std.mem.Allocator.Error!TypeId {
        if (depth >= max_recursion_depth) return .err;
        const root = self.find(ref);
        if (self.nodes.items[root] == .record) {
            return self.resolveRecordRow(root, vars, mode, tail_counts, depth, true);
        }
        return self.resolveDepth(ref, vars, mode, tail_counts, depth);
    }

    fn resolveRecordRow(
        self: *Engine,
        root: Ref,
        vars: *std.AutoHashMap(Ref, u32),
        mode: ResolveMode,
        tail_counts: ?*const std.AutoHashMap(Ref, u32),
        depth: u32,
        ordered: bool,
    ) std.mem.Allocator.Error!TypeId {
        var row: std.ArrayList(FieldRef) = .empty;
        defer row.deinit(self.allocator);
        const tail = (try self.collectRowOf(.record, root, &row)) orelse return .err;
        var fields: std.ArrayList(type_table.Field) = .empty;
        defer fields.deinit(self.allocator);
        for (row.items) |field| {
            try fields.append(self.allocator, .{
                .name = field.name,
                .ty = try self.resolveDepth(field.ref, vars, mode, tail_counts, depth + 1),
            });
        }
        const tail_ty: TypeId = switch (tail) {
            .closed => .none,
            // A row still open at a value boundary never gained extra fields: close it.
            .open => |tail_ref| if (self.isDataTail(tail_ref))
                .data
            else if (self.isDynamicTail(tail_ref))
                .dynamic
            else if (mode == .default or mode == .default_all or (mode == .generalize_fixed and !vars.contains(tail_ref)))
                .none
            else
                try self.resolveDepth(tail_ref, vars, mode, tail_counts, depth + 1),
        };
        return self.types.intern(.{ .record = .{ .fields = fields.items, .tail = tail_ty, .ordered = ordered } });
    }

    fn countEffectTails(self: *Engine, ref: Ref, counts: *std.AutoHashMap(Ref, u32), depth: u32) std.mem.Allocator.Error!void {
        if (depth >= max_recursion_depth) return;
        const root = self.find(ref);
        switch (self.nodes.items[root]) {
            .link => unreachable,
            .concrete, .unbound => {},
            .list, .table, .optional, .task, .widget, .face => |elem| try self.countEffectTails(elem, counts, depth + 1),
            .dict => |d| {
                try self.countEffectTails(d.key, counts, depth + 1);
                try self.countEffectTails(d.value, counts, depth + 1);
            },
            .named_app => |app| {
                for (0..app.args_len) |index| {
                    try self.countEffectTails(self.param_refs.items[app.args_start + index], counts, depth + 1);
                }
            },
            .record, .variant => |rec| {
                const kind: RowKind = if (self.nodes.items[root] == .record) .record else .variant;
                var row: std.ArrayList(FieldRef) = .empty;
                defer row.deinit(self.allocator);
                _ = try self.collectRowOf(kind, root, &row);
                for (row.items) |field| {
                    try self.countEffectTails(field.ref, counts, depth + 1);
                }
                _ = rec;
            },
            .func => |func| {
                for (0..func.params_len) |index| {
                    try self.countEffectTails(self.param_refs.items[func.params_start + index], counts, depth + 1);
                }
                try self.countEffectTails(func.ret, counts, depth + 1);
                var row: std.ArrayList(FieldRef) = .empty;
                defer row.deinit(self.allocator);
                const tail = (try self.collectRowOf(.record, func.effects, &row)) orelse return;
                for (row.items) |field| {
                    try self.countEffectTails(field.ref, counts, depth + 1);
                }
                if (tail == .open) {
                    const entry = try counts.getOrPut(self.find(tail.open));
                    if (entry.found_existing) entry.value_ptr.* += 1 else entry.value_ptr.* = 1;
                }
            },
        }
    }

    fn resolveDepth(
        self: *Engine,
        ref: Ref,
        vars: *std.AutoHashMap(Ref, u32),
        mode: ResolveMode,
        tail_counts: ?*const std.AutoHashMap(Ref, u32),
        depth: u32,
    ) std.mem.Allocator.Error!TypeId {
        if (depth >= max_recursion_depth) return .err;
        const root = self.find(ref);
        return switch (self.nodes.items[root]) {
            .link => unreachable,
            .concrete => |id| id,
            .unbound => |constraint| {
                // In generalize_fixed, a variable already in the scheme stays quantified; one that
                // is not is an ambiguous residual, defaulted rather than minting a new var.
                const defaulting = mode == .default or mode == .default_all or (mode == .generalize_fixed and !vars.contains(root));
                if (defaulting) {
                    if (self.isEffectTail(root)) return .none;
                    if (constraint.seq) return .string;
                    if (constraint.frac) return .decimal;
                    if (!constraint.isEmpty() or mode == .default_all or mode == .generalize_fixed) return .int;
                }
                const entry = try vars.getOrPut(root);
                if (!entry.found_existing) entry.value_ptr.* = @intCast(vars.count() - 1);
                return self.types.intern(.{ .@"var" = .{
                    .index = @intCast(entry.value_ptr.*),
                    .constraint = constraint,
                } });
            },
            .list => |elem| self.types.intern(.{ .list = try self.resolveDepth(elem, vars, mode, tail_counts, depth + 1) }),
            .dict => |d| self.types.intern(.{ .dict = .{
                .key = try self.resolveDepth(d.key, vars, mode, tail_counts, depth + 1),
                .value = try self.resolveDepth(d.value, vars, mode, tail_counts, depth + 1),
            } }),
            .table => |row| self.types.intern(.{ .table = try self.resolveTableRowDepth(row, vars, mode, tail_counts, depth + 1) }),
            .optional => |inner| self.types.intern(.{ .optional = try self.resolveDepth(inner, vars, mode, tail_counts, depth + 1) }),
            .task => |result| self.types.intern(.{ .task = try self.resolveDepth(result, vars, mode, tail_counts, depth + 1) }),
            .widget => |elem| self.types.intern(.{ .widget = try self.resolveDepth(elem, vars, mode, tail_counts, depth + 1) }),
            .face => |elem| self.types.intern(.{ .face = try self.resolveDepth(elem, vars, mode, tail_counts, depth + 1) }),
            .named_app => |app| {
                var args: std.ArrayList(TypeId) = .empty;
                defer args.deinit(self.allocator);
                for (0..app.args_len) |index| {
                    const arg = self.param_refs.items[app.args_start + index];
                    try args.append(self.allocator, try self.resolveDepth(arg, vars, mode, tail_counts, depth + 1));
                }
                return self.types.intern(.{ .named_app = .{ .nominal = app.nominal, .args = args.items } });
            },
            .record => self.resolveRecordRow(root, vars, mode, tail_counts, depth, false),
            .variant => {
                var row: std.ArrayList(FieldRef) = .empty;
                defer row.deinit(self.allocator);
                const tail = (try self.collectRowOf(.variant, root, &row)) orelse return .err;
                var fields: std.ArrayList(type_table.Field) = .empty;
                defer fields.deinit(self.allocator);
                for (row.items) |field| {
                    try fields.append(self.allocator, .{
                        .name = field.name,
                        .ty = try self.resolveDepth(field.ref, vars, mode, tail_counts, depth + 1),
                    });
                }
                const tail_ty: TypeId = switch (tail) {
                    .closed => .none,
                    .open => |tail_ref| if (mode == .default or mode == .default_all or (mode == .generalize_fixed and !vars.contains(tail_ref)))
                        .none
                    else
                        try self.resolveDepth(tail_ref, vars, mode, tail_counts, depth + 1),
                };
                return self.types.intern(.{ .variant = .{ .fields = fields.items, .tail = tail_ty } });
            },
            .func => |func| {
                var params: std.ArrayList(TypeId) = .empty;
                defer params.deinit(self.allocator);
                for (0..func.params_len) |index| {
                    const param = self.param_refs.items[func.params_start + index];
                    try params.append(self.allocator, try self.resolveDepth(param, vars, mode, tail_counts, depth + 1));
                }
                const ret = try self.resolveDepth(func.ret, vars, mode, tail_counts, depth + 1);
                const effects = try self.resolveEffects(func.effects, vars, mode, tail_counts, depth + 1);
                return self.types.intern(.{ .func = .{
                    .params = params.items,
                    .ret = ret,
                    .effects = effects,
                } });
            },
        };
    }

    /// Resolves a function's effect row. A tail variable shared across two or more effect rows
    /// (e.g. a higher-order function's callback and its own row) stays quantified so effects flow
    /// through the call; a singleton tail carries no relationship and collapses to `.none`.
    fn resolveEffects(
        self: *Engine,
        ref: Ref,
        vars: *std.AutoHashMap(Ref, u32),
        mode: ResolveMode,
        tail_counts: ?*const std.AutoHashMap(Ref, u32),
        depth: u32,
    ) std.mem.Allocator.Error!TypeId {
        if (depth >= max_recursion_depth) return .none;
        var row: std.ArrayList(FieldRef) = .empty;
        defer row.deinit(self.allocator);
        const tail = (try self.collectRowOf(.record, ref, &row)) orelse return .none;
        const keep_tail = switch (tail) {
            .closed => false,
            .open => |tail_ref| switch (mode) {
                .default, .default_all => false,
                .generalize_fixed => vars.contains(tail_ref),
                .generalize => if (tail_counts) |counts|
                    (counts.get(self.find(tail_ref)) orelse 0) >= 2
                else
                    false,
            },
        };
        if (row.items.len == 0 and !keep_tail) return .none;
        var fields: std.ArrayList(type_table.Field) = .empty;
        defer fields.deinit(self.allocator);
        for (row.items) |field| {
            try fields.append(self.allocator, .{
                .name = field.name,
                .ty = try self.resolveDepth(field.ref, vars, mode, tail_counts, depth + 1),
            });
        }
        const tail_ty: TypeId = if (keep_tail)
            try self.resolveDepth(tail.open, vars, mode, tail_counts, depth + 1)
        else
            .none;
        return self.types.intern(.{ .record = .{ .fields = fields.items, .tail = tail_ty } });
    }

    /// The interned type when the ref is already concrete, without forcing resolution.
    pub fn peekConcrete(self: *Engine, ref: Ref) ?TypeId {
        return switch (self.nodes.items[self.find(ref)]) {
            .concrete => |id| id,
            else => null,
        };
    }

    /// Whether the ref is an unbound variable carrying the frac constraint.
    pub fn peekFractional(self: *Engine, ref: Ref) bool {
        return switch (self.nodes.items[self.find(ref)]) {
            .unbound => |constraint| constraint.frac,
            else => false,
        };
    }

    /// When `ref` is an unbound variable, returns its canonical root and constraint.
    pub fn peekUnbound(self: *Engine, ref: Ref) ?struct { root: Ref, constraint: Constraint } {
        const root = self.find(ref);
        return switch (self.nodes.items[root]) {
            .unbound => |constraint| .{ .root = root, .constraint = constraint },
            else => null,
        };
    }

    /// Resolves with a private var scope, for standalone observations like type-of.
    pub fn resolveFresh(self: *Engine, ref: Ref, mode: ResolveMode) std.mem.Allocator.Error!TypeId {
        var vars = std.AutoHashMap(Ref, u32).init(self.allocator);
        defer vars.deinit();
        return self.resolve(ref, &vars, mode);
    }

    pub fn resolveFreshTableRow(self: *Engine, ref: Ref, mode: ResolveMode) std.mem.Allocator.Error!TypeId {
        var vars = std.AutoHashMap(Ref, u32).init(self.allocator);
        defer vars.deinit();
        return self.resolveTableRow(ref, &vars, mode);
    }
};

test "unify binds variables and checks constraints" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const v = try engine.fresh(.numeric);
    const float = try engine.concrete(.float);
    try engine.unify(v, float);
    try std.testing.expectEqual(TypeId.float, try engine.resolveFresh(v, .default));

    const w = try engine.fresh(.numeric);
    const boolean = try engine.concrete(.bool);
    try std.testing.expectError(error.Constraint, engine.unify(w, boolean));
}

test "constrained variables default or generalize by mode" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const num = try engine.fresh(.numeric);
    try std.testing.expectEqual(TypeId.int, try engine.resolveFresh(num, .default));
    try std.testing.expectEqual(
        type_table.Type{ .@"var" = .{ .index = 0, .constraint = .numeric } },
        types.get(try engine.resolveFresh(num, .generalize)),
    );

    const param = try engine.fresh(.none);
    const identity = try engine.funcOf(&.{param}, param);
    const resolved = try engine.resolveFresh(identity, .generalize);
    const func = types.get(resolved).func;
    try std.testing.expectEqual(@as(usize, 1), func.params.len);
    try std.testing.expectEqual(func.params[0], func.ret);
    try std.testing.expectEqual(type_table.Type{ .@"var" = .{ .index = 0 } }, types.get(func.ret));
}

test "instantiate restores constraints on quantified variables" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const n0 = try types.intern(.{ .@"var" = .{ .index = 0, .constraint = .numeric } });
    const double = try types.intern(.{ .func = .{ .params = &.{n0}, .ret = n0 } });

    var vars = std.AutoHashMap(u32, Ref).init(std.testing.allocator);
    defer vars.deinit();
    const a = try engine.instantiate(double, &vars);

    const boolean = try engine.concrete(.bool);
    const result = try engine.fresh(.none);
    const call_shape = try engine.funcOf(&.{boolean}, result);
    try std.testing.expectError(error.Constraint, engine.unify(a, call_shape));
}

test "instantiate gives fresh variables per call" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const v0 = try types.intern(.{ .@"var" = .{ .index = 0 } });
    const identity = try types.intern(.{ .func = .{ .params = &.{v0}, .ret = v0 } });

    var vars = std.AutoHashMap(u32, Ref).init(std.testing.allocator);
    defer vars.deinit();
    const a = try engine.instantiate(identity, &vars);

    const int_ref = try engine.concrete(.int);
    const result = try engine.fresh(.none);
    const call_shape = try engine.funcOf(&.{int_ref}, result);
    try engine.unify(a, call_shape);
    try std.testing.expectEqual(TypeId.int, try engine.resolveFresh(result, .default));
}

test "occurs check rejects recursive constrained list without cycle" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const a = try engine.fresh(.equatable);
    const list_a = try engine.listOf(a);
    try std.testing.expectError(error.Mismatch, engine.unify(a, list_a));
    // Graph stays acyclic and resolvable after the failed unification.
    _ = try engine.resolveFresh(a, .generalize);
    _ = try engine.resolveFresh(list_a, .generalize);
}

test "failed compound unification does not corrupt graph with cycle" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const l_int = try engine.listOf(try engine.concrete(.int));
    const l_str = try engine.listOf(try engine.concrete(.string));
    try std.testing.expectError(error.Mismatch, engine.unify(l_int, l_str));

    const resolved_int = try engine.resolveFresh(l_int, .default);
    const resolved_str = try engine.resolveFresh(l_str, .default);
    try std.testing.expectEqual(TypeId.int, types.get(resolved_int).list);
    try std.testing.expectEqual(TypeId.string, types.get(resolved_str).list);
}

test "equatable propagates across chained record rows" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const a_name = try types.internName("a");
    const b_name = try types.internName("b");
    const fn_ref = try engine.funcOf(&.{try engine.concrete(.int)}, try engine.concrete(.int));
    const tail = try engine.recordOf(&.{.{ .name = b_name, .ref = fn_ref }});
    const rec = try engine.openRecordOf(&.{.{ .name = a_name, .ref = try engine.concrete(.int) }}, tail);
    const eq_var = try engine.fresh(.equatable);
    try std.testing.expectError(error.Constraint, engine.unify(eq_var, rec));
}

test "generalize_fixed defaults unmapped numeric vars and closes open tails" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const a_name = try types.internName("a");
    const num = try engine.fresh(.numeric);
    const open_tail = try engine.fresh(.none);
    const rec = try engine.openRecordOf(&.{.{ .name = a_name, .ref = num }}, open_tail);

    var fixed = std.AutoHashMap(Ref, u32).init(std.testing.allocator);
    defer fixed.deinit();
    const resolved = try engine.resolve(rec, &fixed, .generalize_fixed);
    const rec_ty = types.get(resolved).record;
    try std.testing.expectEqual(TypeId.none, rec_ty.tail);
    try std.testing.expectEqual(@as(usize, 1), rec_ty.fields.len);
    try std.testing.expectEqual(TypeId.int, rec_ty.fields[0].ty);
}

test "record and variant rows do not unify" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const tag_name = try types.internName("ok");
    const rec = try engine.recordOf(&.{.{ .name = tag_name, .ref = try engine.concrete(.int) }});
    const variant = try engine.variantOf(&.{.{ .name = tag_name, .ref = try engine.concrete(.int) }}, no_tail);
    try std.testing.expectError(error.Mismatch, engine.unify(rec, variant));
}

test "concrete eagerly expands compound types and unifies reordered records" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const a_name = try types.internName("a");
    const b_name = try types.internName("b");
    const ab_ty = try types.intern(.{ .record = .{ .fields = &.{
        .{ .name = a_name, .ty = .int },
        .{ .name = b_name, .ty = .string },
    } } });
    const ba_ty = try types.intern(.{ .record = .{ .fields = &.{
        .{ .name = b_name, .ty = .string },
        .{ .name = a_name, .ty = .int },
    } } });
    const ab_ref = try engine.concrete(ab_ty);
    const ba_ref = try engine.concrete(ba_ty);
    try std.testing.expect(engine.peekConcrete(ab_ref) == null);
    try std.testing.expect(engine.recordFields(ab_ref) != null);
    try engine.unify(ab_ref, ba_ref);
}

test "tryUnify rolls back partial bindings on failure" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    const a_name = try types.internName("a");
    const b_name = try types.internName("b");
    const v = try engine.fresh(.none);
    const left = try engine.recordOf(&.{
        .{ .name = a_name, .ref = v },
        .{ .name = b_name, .ref = try engine.concrete(.int) },
    });
    const right = try engine.recordOf(&.{
        .{ .name = a_name, .ref = try engine.concrete(.string) },
        .{ .name = b_name, .ref = try engine.concrete(.bool) },
    });
    // Field `a` would bind `v = string` before field `b` fails (`int` vs `bool`).
    try std.testing.expect(!try engine.tryUnify(left, right));
    // Rollback must leave `v` completely unbound so it can still unify with `int`.
    try std.testing.expect(engine.isUnconstrained(v));
    try engine.unify(v, try engine.concrete(.int));
    try std.testing.expectEqual(TypeId.int, try engine.resolveFresh(v, .default));
}

test "shared effect tail generalizes across higher-order function schemes" {
    var types = try type_table.Table.init(std.testing.allocator);
    defer types.deinit();
    var engine = Engine.init(std.testing.allocator, &types);
    defer engine.deinit();

    // `apply = fn f x -> f x`: callback and outer fn share one open effect row.
    const shared_effects = try engine.freshEffects();
    const a = try engine.fresh(.none);
    const b = try engine.fresh(.none);
    const cb = try engine.funcWith(&.{a}, b, shared_effects);
    const apply_fn = try engine.funcWith(&.{ cb, a }, b, shared_effects);
    const scheme = try engine.resolveFresh(apply_fn, .generalize);

    // Instantiate `apply` with an effectful callback performing `!ask`.
    var vars = std.AutoHashMap(u32, Ref).init(std.testing.allocator);
    defer vars.deinit();
    const inst = try engine.instantiate(scheme, &vars);

    const ask = try types.internName("ask");
    const ask_op = try engine.funcOf(&.{try engine.concrete(.int)}, try engine.concrete(.int));
    const cb_effects = try engine.openRecordOf(&.{.{ .name = ask, .ref = ask_op }}, try engine.freshEffectTail());
    const boom = try engine.funcWith(&.{try engine.concrete(.int)}, try engine.concrete(.int), cb_effects);

    const caller_effects = try engine.freshEffects();
    const result = try engine.fresh(.none);
    const call_shape = try engine.funcWith(&.{ boom, try engine.concrete(.int) }, result, caller_effects);
    try engine.unify(inst, call_shape);

    // Caller's effect row must now contain `!ask`.
    const outer = try engine.funcWith(&.{}, result, caller_effects);
    const resolved_outer = try engine.resolveFresh(outer, .default);
    const outer_effects = types.get(resolved_outer).func.effects;
    try std.testing.expect(outer_effects != .none);
    try std.testing.expectEqual(@as(usize, 1), types.get(outer_effects).record.fields.len);
    try std.testing.expectEqual(ask, types.get(outer_effects).record.fields[0].name);

    // Singleton effect tail on a first-order fn still collapses to `.none`.
    const inc = try engine.funcOf(&.{try engine.concrete(.int)}, try engine.concrete(.int));
    const inc_scheme = try engine.resolveFresh(inc, .generalize);
    try std.testing.expectEqual(TypeId.none, types.get(inc_scheme).func.effects);
}
