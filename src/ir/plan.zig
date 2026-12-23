//! Logical relational query plan IR embedded in `ssa.Program`.
//!
//! Each `Plan` is a typed arena of relational algebra nodes referenced by one `exec_plan` op in
//! an enclosing `ssa.Function`. External SSA values (scanned tables/lists, closure captures,
//! presentation programs) arrive via `exec_plan`'s operand list and are addressed inside the plan
//! by `InputSlot`, while row-level expressions reference child `ssa.Function`s so `inline` and
//! `blend` optimize them before `plan_opt` and `plan_lower`.

const std = @import("std");
const obj_mod = @import("../runtime/object.zig");
const source_mod = @import("../base/source.zig");
const type_table = @import("../runtime/type_table.zig");

pub const TypeId = type_table.TypeId;
pub const Atom = source_mod.Atom;

pub const PlanId = u32;
pub const NodeId = u32;
pub const InputSlot = u32;

pub const no_node: NodeId = std.math.maxInt(u32);
pub const no_input: InputSlot = std.math.maxInt(u32);

/// Canonical column bitmask for closed tables (up to 64 columns).
/// A `null` mask means all columns are required (open/dynamic rows, whole-row escapes, or root).
pub const ColMask = u64;

pub fn allColsMask(col_count: usize) ColMask {
    if (col_count == 0) return 0;
    if (col_count >= 64) return ~@as(u64, 0);
    return (@as(u64, 1) << @as(u6, @intCast(col_count))) - 1;
}

pub inline fn colBit(slot: usize) ColMask {
    std.debug.assert(slot < 64);
    return @as(u64, 1) << @as(u6, @intCast(slot));
}

pub inline fn maskHasCol(mask: ?ColMask, slot: usize) bool {
    const m = mask orelse return true;
    if (slot >= 64) return true;
    return (m & colBit(slot)) != 0;
}

/// Contiguous slice range inside one of `Plan`'s flat typed pools.
pub fn Range(comptime T: type) type {
    return struct {
        start: u32 = 0,
        len: u32 = 0,

        pub fn slice(self: @This(), pool: []const T) []const T {
            return pool[self.start..][0..self.len];
        }

        pub fn sliceMut(self: @This(), pool: []T) []T {
            return pool[self.start..][0..self.len];
        }

        pub fn inBounds(self: @This(), pool_len: usize) bool {
            return @as(usize, self.start) + @as(usize, self.len) <= pool_len;
        }
    };
}

/// Row-level expression referencing a child `ssa.Function` plus its captured `InputSlot`s.
pub const RowExpr = struct {
    func_index: u32,
    captures: Range(InputSlot) = .{},
};

pub const ProjectCol = struct {
    out_slot: u16,
    value: Value,
    /// Earlier `ProjectCol` eval indices this column depends on.
    deps: Range(u32) = .{},
    /// Optional presentation program from the enclosing function (`no_input` if none).
    presentation: InputSlot = no_input,

    pub const Value = union(enum) {
        /// Direct pass-through of input canonical column slot.
        pick: u32,
        /// Per-row closure taking `($row, dep_0.., captures...)`.
        expr: RowExpr,
    };
};

pub const SortKey = struct {
    expr: RowExpr,
    dt: obj_mod.DataType,
    descending: bool = false,
};

pub const KeyExpr = struct {
    expr: RowExpr,
    dt: obj_mod.DataType,
};

pub const GroupField = union(enum) {
    key: RowExpr,
    aggregate: struct {
        value: ?RowExpr = null,
        reducer: obj_mod.Reducer,
        dt: obj_mod.DataType,
    },
    nest: void,
};

pub const RunningField = union(enum) {
    keep: void,
    aggregate: struct {
        value: ?RowExpr = null,
        reducer: obj_mod.Reducer,
        dt: obj_mod.DataType,
        offset: u8 = 0,
    },
};

pub const JoinKey = struct {
    left_col: u32,
    right_col: u32,
};

pub const Node = union(enum) {
    scan: struct {
        input: InputSlot,
        /// Table or list TypeId of the scanned value.
        table_ty: TypeId,
        /// Canonical columns required downstream (`null` = all).
        needed_cols: ?ColMask = null,
    },
    filter: struct {
        input: NodeId,
        predicate: RowExpr,
    },
    map: struct {
        input: NodeId,
        func: RowExpr,
        result_ty: TypeId,
    },
    project: struct {
        input: NodeId,
        cols: Range(ProjectCol),
        result_ty: TypeId,
    },
    project_row: struct {
        input: NodeId,
        func: RowExpr,
        result_ty: TypeId,
    },
    sort: struct {
        input: NodeId,
        keys: Range(SortKey),
        /// Canonical columns required downstream (`null` = all).
        needed_cols: ?ColMask = null,
    },
    aggregate: struct {
        input: NodeId,
        /// Null for bare `count` (no operand expression).
        value: ?RowExpr = null,
        reducer: obj_mod.Reducer,
        dt: obj_mod.DataType,
        result_ty: TypeId,
    },
    group: struct {
        input: NodeId,
        fields: Range(GroupField),
        row_ty: TypeId,
    },
    running: struct {
        input: NodeId,
        fields: Range(RunningField),
        keys: Range(KeyExpr),
        row_ty: TypeId,
    },
    distinct: struct {
        input: NodeId,
        result_ty: TypeId,
    },
    join: struct {
        left: NodeId,
        right: NodeId,
        keys: Range(JoinKey),
        lookup: bool,
        sub_row: TypeId,
        result_row: TypeId,
        left_row: TypeId,
        right_row: TypeId,
        /// Canonical columns of `result_row` required downstream (`null` = all).
        needed_cols: ?ColMask = null,
    },
};

pub const Plan = struct {
    root: NodeId = no_node,
    input_count: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    origins: std.ArrayList(Atom) = .empty,
    captures: std.ArrayList(InputSlot) = .empty,
    deps: std.ArrayList(u32) = .empty,
    project_cols: std.ArrayList(ProjectCol) = .empty,
    sort_keys: std.ArrayList(SortKey) = .empty,
    key_exprs: std.ArrayList(KeyExpr) = .empty,
    group_fields: std.ArrayList(GroupField) = .empty,
    running_fields: std.ArrayList(RunningField) = .empty,
    join_keys: std.ArrayList(JoinKey) = .empty,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.join_keys.deinit(allocator);
        self.running_fields.deinit(allocator);
        self.group_fields.deinit(allocator);
        self.key_exprs.deinit(allocator);
        self.sort_keys.deinit(allocator);
        self.project_cols.deinit(allocator);
        self.deps.deinit(allocator);
        self.captures.deinit(allocator);
        self.origins.deinit(allocator);
        self.nodes.deinit(allocator);
        self.* = undefined;
    }

    pub fn clone(self: *const Plan, allocator: std.mem.Allocator) !Plan {
        var out: Plan = .{
            .root = self.root,
            .input_count = self.input_count,
        };
        errdefer out.deinit(allocator);
        try out.nodes.appendSlice(allocator, self.nodes.items);
        try out.origins.appendSlice(allocator, self.origins.items);
        try out.captures.appendSlice(allocator, self.captures.items);
        try out.deps.appendSlice(allocator, self.deps.items);
        try out.project_cols.appendSlice(allocator, self.project_cols.items);
        try out.sort_keys.appendSlice(allocator, self.sort_keys.items);
        try out.key_exprs.appendSlice(allocator, self.key_exprs.items);
        try out.group_fields.appendSlice(allocator, self.group_fields.items);
        try out.running_fields.appendSlice(allocator, self.running_fields.items);
        try out.join_keys.appendSlice(allocator, self.join_keys.items);
        return out;
    }

    pub fn addNode(self: *Plan, allocator: std.mem.Allocator, node: Node, origin: Atom) !NodeId {
        try self.nodes.ensureUnusedCapacity(allocator, 1);
        try self.origins.ensureUnusedCapacity(allocator, 1);
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(node);
        self.origins.appendAssumeCapacity(origin);
        return id;
    }

    pub fn addCaptures(self: *Plan, allocator: std.mem.Allocator, slots: []const InputSlot) !Range(InputSlot) {
        const start: u32 = @intCast(self.captures.items.len);
        try self.captures.appendSlice(allocator, slots);
        return .{ .start = start, .len = @intCast(slots.len) };
    }

    pub fn addDeps(self: *Plan, allocator: std.mem.Allocator, items: []const u32) !Range(u32) {
        const start: u32 = @intCast(self.deps.items.len);
        try self.deps.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addProjectCols(self: *Plan, allocator: std.mem.Allocator, items: []const ProjectCol) !Range(ProjectCol) {
        const start: u32 = @intCast(self.project_cols.items.len);
        try self.project_cols.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addSortKeys(self: *Plan, allocator: std.mem.Allocator, items: []const SortKey) !Range(SortKey) {
        const start: u32 = @intCast(self.sort_keys.items.len);
        try self.sort_keys.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addKeyExprs(self: *Plan, allocator: std.mem.Allocator, items: []const KeyExpr) !Range(KeyExpr) {
        const start: u32 = @intCast(self.key_exprs.items.len);
        try self.key_exprs.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addGroupFields(self: *Plan, allocator: std.mem.Allocator, items: []const GroupField) !Range(GroupField) {
        const start: u32 = @intCast(self.group_fields.items.len);
        try self.group_fields.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addRunningFields(self: *Plan, allocator: std.mem.Allocator, items: []const RunningField) !Range(RunningField) {
        const start: u32 = @intCast(self.running_fields.items.len);
        try self.running_fields.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    pub fn addJoinKeys(self: *Plan, allocator: std.mem.Allocator, items: []const JoinKey) !Range(JoinKey) {
        const start: u32 = @intCast(self.join_keys.items.len);
        try self.join_keys.appendSlice(allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    /// Visits every `RowExpr` reachable from `self.root` (mutable).
    pub fn forEachRowExprMut(
        self: *Plan,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(*RowExpr, undefined))) {
        if (self.root == no_node or self.root >= self.nodes.items.len) return;
        return self.visitNodeRowExprsMut(self.root, ctx, visit);
    }

    fn visitNodeRowExprsMut(
        self: *Plan,
        node_id: NodeId,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(*RowExpr, undefined))) {
        const is_err = @typeInfo(@TypeOf(visit(ctx, @as(*RowExpr, undefined)))) == .error_union;
        switch (self.nodes.items[node_id]) {
            .scan => {},
            .distinct => |d| {
                if (is_err) try self.visitNodeRowExprsMut(d.input, ctx, visit) else self.visitNodeRowExprsMut(d.input, ctx, visit);
            },
            .filter => |*f| {
                if (is_err) {
                    try self.visitNodeRowExprsMut(f.input, ctx, visit);
                    try visit(ctx, &f.predicate);
                } else {
                    self.visitNodeRowExprsMut(f.input, ctx, visit);
                    visit(ctx, &f.predicate);
                }
            },
            .map => |*m| {
                if (is_err) {
                    try self.visitNodeRowExprsMut(m.input, ctx, visit);
                    try visit(ctx, &m.func);
                } else {
                    self.visitNodeRowExprsMut(m.input, ctx, visit);
                    visit(ctx, &m.func);
                }
            },
            .project_row => |*p| {
                if (is_err) {
                    try self.visitNodeRowExprsMut(p.input, ctx, visit);
                    try visit(ctx, &p.func);
                } else {
                    self.visitNodeRowExprsMut(p.input, ctx, visit);
                    visit(ctx, &p.func);
                }
            },
            .project => |p| {
                if (is_err) try self.visitNodeRowExprsMut(p.input, ctx, visit) else self.visitNodeRowExprsMut(p.input, ctx, visit);
                for (p.cols.sliceMut(self.project_cols.items)) |*col| {
                    switch (col.value) {
                        .pick => {},
                        .expr => |*e| if (is_err) try visit(ctx, e) else visit(ctx, e),
                    }
                }
            },
            .sort => |s| {
                if (is_err) try self.visitNodeRowExprsMut(s.input, ctx, visit) else self.visitNodeRowExprsMut(s.input, ctx, visit);
                for (s.keys.sliceMut(self.sort_keys.items)) |*k| {
                    if (is_err) try visit(ctx, &k.expr) else visit(ctx, &k.expr);
                }
            },
            .aggregate => |*a| {
                if (is_err) try self.visitNodeRowExprsMut(a.input, ctx, visit) else self.visitNodeRowExprsMut(a.input, ctx, visit);
                if (a.value) |*e| {
                    if (is_err) try visit(ctx, e) else visit(ctx, e);
                }
            },
            .group => |g| {
                if (is_err) try self.visitNodeRowExprsMut(g.input, ctx, visit) else self.visitNodeRowExprsMut(g.input, ctx, visit);
                for (g.fields.sliceMut(self.group_fields.items)) |*field| {
                    switch (field.*) {
                        .key => |*e| if (is_err) try visit(ctx, e) else visit(ctx, e),
                        .aggregate => |*ag| if (ag.value) |*e| {
                            if (is_err) try visit(ctx, e) else visit(ctx, e);
                        },
                        .nest => {},
                    }
                }
            },
            .running => |r| {
                if (is_err) try self.visitNodeRowExprsMut(r.input, ctx, visit) else self.visitNodeRowExprsMut(r.input, ctx, visit);
                for (r.fields.sliceMut(self.running_fields.items)) |*field| {
                    switch (field.*) {
                        .keep => {},
                        .aggregate => |*ag| if (ag.value) |*e| {
                            if (is_err) try visit(ctx, e) else visit(ctx, e);
                        },
                    }
                }
                for (r.keys.sliceMut(self.key_exprs.items)) |*k| {
                    if (is_err) try visit(ctx, &k.expr) else visit(ctx, &k.expr);
                }
            },
            .join => |j| {
                if (is_err) {
                    try self.visitNodeRowExprsMut(j.left, ctx, visit);
                    try self.visitNodeRowExprsMut(j.right, ctx, visit);
                } else {
                    self.visitNodeRowExprsMut(j.left, ctx, visit);
                    self.visitNodeRowExprsMut(j.right, ctx, visit);
                }
            },
        }
    }

    /// Visits every `RowExpr` reachable from `self.root` (read-only).
    pub fn forEachRowExpr(
        self: *const Plan,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(RowExpr, undefined))) {
        if (self.root == no_node or self.root >= self.nodes.items.len) return;
        return self.visitNodeRowExprs(self.root, ctx, visit);
    }

    fn visitNodeRowExprs(
        self: *const Plan,
        node_id: NodeId,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(RowExpr, undefined))) {
        const is_err = @typeInfo(@TypeOf(visit(ctx, @as(RowExpr, undefined)))) == .error_union;
        switch (self.nodes.items[node_id]) {
            .scan => {},
            .distinct => |d| {
                if (is_err) try self.visitNodeRowExprs(d.input, ctx, visit) else self.visitNodeRowExprs(d.input, ctx, visit);
            },
            .filter => |f| {
                if (is_err) {
                    try self.visitNodeRowExprs(f.input, ctx, visit);
                    try visit(ctx, f.predicate);
                } else {
                    self.visitNodeRowExprs(f.input, ctx, visit);
                    visit(ctx, f.predicate);
                }
            },
            .map => |m| {
                if (is_err) {
                    try self.visitNodeRowExprs(m.input, ctx, visit);
                    try visit(ctx, m.func);
                } else {
                    self.visitNodeRowExprs(m.input, ctx, visit);
                    visit(ctx, m.func);
                }
            },
            .project_row => |p| {
                if (is_err) {
                    try self.visitNodeRowExprs(p.input, ctx, visit);
                    try visit(ctx, p.func);
                } else {
                    self.visitNodeRowExprs(p.input, ctx, visit);
                    visit(ctx, p.func);
                }
            },
            .project => |p| {
                if (is_err) try self.visitNodeRowExprs(p.input, ctx, visit) else self.visitNodeRowExprs(p.input, ctx, visit);
                for (p.cols.slice(self.project_cols.items)) |col| {
                    switch (col.value) {
                        .pick => {},
                        .expr => |e| if (is_err) try visit(ctx, e) else visit(ctx, e),
                    }
                }
            },
            .sort => |s| {
                if (is_err) try self.visitNodeRowExprs(s.input, ctx, visit) else self.visitNodeRowExprs(s.input, ctx, visit);
                for (s.keys.slice(self.sort_keys.items)) |k| {
                    if (is_err) try visit(ctx, k.expr) else visit(ctx, k.expr);
                }
            },
            .aggregate => |a| {
                if (is_err) try self.visitNodeRowExprs(a.input, ctx, visit) else self.visitNodeRowExprs(a.input, ctx, visit);
                if (a.value) |e| {
                    if (is_err) try visit(ctx, e) else visit(ctx, e);
                }
            },
            .group => |g| {
                if (is_err) try self.visitNodeRowExprs(g.input, ctx, visit) else self.visitNodeRowExprs(g.input, ctx, visit);
                for (g.fields.slice(self.group_fields.items)) |field| {
                    switch (field) {
                        .key => |e| if (is_err) try visit(ctx, e) else visit(ctx, e),
                        .aggregate => |ag| if (ag.value) |e| {
                            if (is_err) try visit(ctx, e) else visit(ctx, e);
                        },
                        .nest => {},
                    }
                }
            },
            .running => |r| {
                if (is_err) try self.visitNodeRowExprs(r.input, ctx, visit) else self.visitNodeRowExprs(r.input, ctx, visit);
                for (r.fields.slice(self.running_fields.items)) |field| {
                    switch (field) {
                        .keep => {},
                        .aggregate => |ag| if (ag.value) |e| {
                            if (is_err) try visit(ctx, e) else visit(ctx, e);
                        },
                    }
                }
                for (r.keys.slice(self.key_exprs.items)) |k| {
                    if (is_err) try visit(ctx, k.expr) else visit(ctx, k.expr);
                }
            },
            .join => |j| {
                if (is_err) {
                    try self.visitNodeRowExprs(j.left, ctx, visit);
                    try self.visitNodeRowExprs(j.right, ctx, visit);
                } else {
                    self.visitNodeRowExprs(j.left, ctx, visit);
                    self.visitNodeRowExprs(j.right, ctx, visit);
                }
            },
        }
    }

    /// Structural semantic hash of the reachable plan tree (skipping source origins) so `PassLog`
    /// detects whether `plan_opt` rewrote a plan.
    pub fn hash(self: *const Plan, h: *std.hash.Wyhash) void {
        h.update(std.mem.asBytes(&self.input_count));
        if (self.root == no_node or self.root >= self.nodes.items.len) {
            const none: u8 = 0xFF;
            h.update(&.{none});
            return;
        }
        self.hashNode(self.root, h);
    }

    fn hashRowExpr(self: *const Plan, expr: RowExpr, h: *std.hash.Wyhash) void {
        h.update(std.mem.asBytes(&expr.func_index));
        const caps = expr.captures.slice(self.captures.items);
        const len: u32 = @intCast(caps.len);
        h.update(std.mem.asBytes(&len));
        h.update(std.mem.sliceAsBytes(caps));
    }

    fn hashMask(mask: ?ColMask, h: *std.hash.Wyhash) void {
        const tag: u8 = if (mask != null) 1 else 0;
        h.update(&.{tag});
        if (mask) |m| h.update(std.mem.asBytes(&m));
    }

    fn hashNode(self: *const Plan, node_id: NodeId, h: *std.hash.Wyhash) void {
        const node = self.nodes.items[node_id];
        const tag: u8 = @backingInt(node);
        h.update(&.{tag});
        switch (node) {
            .scan => |s| {
                h.update(std.mem.asBytes(&s.input));
                h.update(std.mem.asBytes(&s.table_ty));
                hashMask(s.needed_cols, h);
            },
            .filter => |f| {
                self.hashNode(f.input, h);
                self.hashRowExpr(f.predicate, h);
            },
            .map => |m| {
                self.hashNode(m.input, h);
                self.hashRowExpr(m.func, h);
                h.update(std.mem.asBytes(&m.result_ty));
            },
            .project => |p| {
                self.hashNode(p.input, h);
                h.update(std.mem.asBytes(&p.result_ty));
                const cols = p.cols.slice(self.project_cols.items);
                const len: u32 = @intCast(cols.len);
                h.update(std.mem.asBytes(&len));
                for (cols) |c| {
                    h.update(std.mem.asBytes(&c.out_slot));
                    h.update(std.mem.asBytes(&c.presentation));
                    const deps = c.deps.slice(self.deps.items);
                    const dlen: u32 = @intCast(deps.len);
                    h.update(std.mem.asBytes(&dlen));
                    h.update(std.mem.sliceAsBytes(deps));
                    switch (c.value) {
                        .pick => |slot| {
                            h.update(&.{0});
                            h.update(std.mem.asBytes(&slot));
                        },
                        .expr => |e| {
                            h.update(&.{1});
                            self.hashRowExpr(e, h);
                        },
                    }
                }
            },
            .project_row => |p| {
                self.hashNode(p.input, h);
                self.hashRowExpr(p.func, h);
                h.update(std.mem.asBytes(&p.result_ty));
            },
            .sort => |s| {
                self.hashNode(s.input, h);
                hashMask(s.needed_cols, h);
                const keys = s.keys.slice(self.sort_keys.items);
                const len: u32 = @intCast(keys.len);
                h.update(std.mem.asBytes(&len));
                for (keys) |k| {
                    self.hashRowExpr(k.expr, h);
                    h.update(&.{ @backingInt(k.dt), @intFromBool(k.descending) });
                }
            },
            .aggregate => |a| {
                self.hashNode(a.input, h);
                h.update(&.{ @backingInt(a.reducer), @backingInt(a.dt) });
                h.update(std.mem.asBytes(&a.result_ty));
                if (a.value) |e| {
                    h.update(&.{1});
                    self.hashRowExpr(e, h);
                } else {
                    h.update(&.{0});
                }
            },
            .group => |g| {
                self.hashNode(g.input, h);
                h.update(std.mem.asBytes(&g.row_ty));
                const fields = g.fields.slice(self.group_fields.items);
                const len: u32 = @intCast(fields.len);
                h.update(std.mem.asBytes(&len));
                for (fields) |field| {
                    const ft: u8 = @backingInt(field);
                    h.update(&.{ft});
                    switch (field) {
                        .key => |e| self.hashRowExpr(e, h),
                        .aggregate => |ag| {
                            h.update(&.{ @backingInt(ag.reducer), @backingInt(ag.dt) });
                            if (ag.value) |e| {
                                h.update(&.{1});
                                self.hashRowExpr(e, h);
                            } else h.update(&.{0});
                        },
                        .nest => {},
                    }
                }
            },
            .running => |r| {
                self.hashNode(r.input, h);
                h.update(std.mem.asBytes(&r.row_ty));
                const fields = r.fields.slice(self.running_fields.items);
                const flen: u32 = @intCast(fields.len);
                h.update(std.mem.asBytes(&flen));
                for (fields) |field| {
                    const ft: u8 = @backingInt(field);
                    h.update(&.{ft});
                    switch (field) {
                        .keep => {},
                        .aggregate => |ag| {
                            h.update(&.{ @backingInt(ag.reducer), @backingInt(ag.dt), ag.offset });
                            if (ag.value) |e| {
                                h.update(&.{1});
                                self.hashRowExpr(e, h);
                            } else h.update(&.{0});
                        },
                    }
                }
                const keys = r.keys.slice(self.key_exprs.items);
                const klen: u32 = @intCast(keys.len);
                h.update(std.mem.asBytes(&klen));
                for (keys) |k| {
                    self.hashRowExpr(k.expr, h);
                    h.update(&.{@backingInt(k.dt)});
                }
            },
            .distinct => |d| {
                self.hashNode(d.input, h);
                h.update(std.mem.asBytes(&d.result_ty));
            },
            .join => |j| {
                self.hashNode(j.left, h);
                self.hashNode(j.right, h);
                h.update(&.{@intFromBool(j.lookup)});
                h.update(std.mem.asBytes(&j.sub_row));
                h.update(std.mem.asBytes(&j.result_row));
                h.update(std.mem.asBytes(&j.left_row));
                h.update(std.mem.asBytes(&j.right_row));
                hashMask(j.needed_cols, h);
                const keys = j.keys.slice(self.join_keys.items);
                const klen: u32 = @intCast(keys.len);
                h.update(std.mem.asBytes(&klen));
                h.update(std.mem.sliceAsBytes(keys));
            },
        }
    }

    pub fn format(self: *const Plan, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.root == no_node or self.root >= self.nodes.items.len) {
            try writer.writeAll("  <empty plan>\n");
            return;
        }
        try self.formatNode(self.root, 1, writer);
    }

    fn formatRowExpr(self: *const Plan, expr: RowExpr, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("f{d}", .{expr.func_index});
        const caps = expr.captures.slice(self.captures.items);
        if (caps.len > 0) {
            try writer.writeByte('(');
            for (caps, 0..) |slot, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("in{d}", .{slot});
            }
            try writer.writeByte(')');
        }
    }

    fn formatMask(mask: ?ColMask, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (mask) |m| try writer.print(" cols=0x{x}", .{m});
    }

    fn formatNode(self: *const Plan, node_id: NodeId, depth: usize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (0..depth) |_| try writer.writeAll("  ");
        switch (self.nodes.items[node_id]) {
            .scan => |s| {
                try writer.print("scan in{d} ty{d}", .{ s.input, @backingInt(s.table_ty) });
                try formatMask(s.needed_cols, writer);
                try writer.writeByte('\n');
            },
            .filter => |f| {
                try writer.writeAll("filter ");
                try self.formatRowExpr(f.predicate, writer);
                try writer.writeByte('\n');
                try self.formatNode(f.input, depth + 1, writer);
            },
            .map => |m| {
                try writer.writeAll("map ");
                try self.formatRowExpr(m.func, writer);
                try writer.print(" -> ty{d}\n", .{@backingInt(m.result_ty)});
                try self.formatNode(m.input, depth + 1, writer);
            },
            .project => |p| {
                const cols = p.cols.slice(self.project_cols.items);
                try writer.print("project ty{d}", .{@backingInt(p.result_ty)});
                for (cols) |c| {
                    try writer.print(" [s{d}=", .{c.out_slot});
                    switch (c.value) {
                        .pick => |slot| try writer.print("pick:{d}", .{slot}),
                        .expr => |e| try self.formatRowExpr(e, writer),
                    }
                    if (c.presentation != no_input) try writer.print(" pres=in{d}", .{c.presentation});
                    try writer.writeByte(']');
                }
                try writer.writeByte('\n');
                try self.formatNode(p.input, depth + 1, writer);
            },
            .project_row => |p| {
                try writer.writeAll("project_row ");
                try self.formatRowExpr(p.func, writer);
                try writer.print(" -> ty{d}\n", .{@backingInt(p.result_ty)});
                try self.formatNode(p.input, depth + 1, writer);
            },
            .sort => |s| {
                try writer.writeAll("sort");
                for (s.keys.slice(self.sort_keys.items)) |k| {
                    try writer.writeByte(' ');
                    if (k.descending) try writer.writeByte('-');
                    try self.formatRowExpr(k.expr, writer);
                }
                try formatMask(s.needed_cols, writer);
                try writer.writeByte('\n');
                try self.formatNode(s.input, depth + 1, writer);
            },
            .aggregate => |a| {
                try writer.print("aggregate {s} dt={s}", .{ @tagName(a.reducer), @tagName(a.dt) });
                if (a.value) |e| {
                    try writer.writeByte(' ');
                    try self.formatRowExpr(e, writer);
                }
                try writer.writeByte('\n');
                try self.formatNode(a.input, depth + 1, writer);
            },
            .group => |g| {
                try writer.print("group ty{d}", .{@backingInt(g.row_ty)});
                for (g.fields.slice(self.group_fields.items)) |field| {
                    switch (field) {
                        .key => |e| {
                            try writer.writeAll(" key:");
                            try self.formatRowExpr(e, writer);
                        },
                        .aggregate => |ag| {
                            try writer.print(" {s}", .{@tagName(ag.reducer)});
                            if (ag.value) |e| {
                                try writer.writeByte(':');
                                try self.formatRowExpr(e, writer);
                            }
                        },
                        .nest => try writer.writeAll(" nest"),
                    }
                }
                try writer.writeByte('\n');
                try self.formatNode(g.input, depth + 1, writer);
            },
            .running => |r| {
                try writer.print("running ty{d}", .{@backingInt(r.row_ty)});
                for (r.keys.slice(self.key_exprs.items)) |k| {
                    try writer.writeAll(" by:");
                    try self.formatRowExpr(k.expr, writer);
                }
                try writer.writeByte('\n');
                try self.formatNode(r.input, depth + 1, writer);
            },
            .distinct => |d| {
                try writer.print("distinct ty{d}\n", .{@backingInt(d.result_ty)});
                try self.formatNode(d.input, depth + 1, writer);
            },
            .join => |j| {
                try writer.writeAll(if (j.lookup) "lookup" else "embed");
                for (j.keys.slice(self.join_keys.items)) |k| {
                    try writer.print(" {d}=={d}", .{ k.left_col, k.right_col });
                }
                try formatMask(j.needed_cols, writer);
                try writer.writeByte('\n');
                try self.formatNode(j.left, depth + 1, writer);
                try self.formatNode(j.right, depth + 1, writer);
            },
        }
    }
};

/// Imports a copy of `src` (rooted at `src.root`) into `dst`, offsetting all `InputSlot`s by
/// `slot_offset`, and returns the new `NodeId` of `src.root` inside `dst`.
pub fn spliceSubplan(
    dst: *Plan,
    allocator: std.mem.Allocator,
    src: *const Plan,
    slot_offset: InputSlot,
) !NodeId {
    return spliceNode(dst, allocator, src, src.root, slot_offset);
}

fn copyRowExpr(dst: *Plan, allocator: std.mem.Allocator, src: *const Plan, expr: RowExpr, slot_offset: InputSlot) !RowExpr {
    const src_caps = expr.captures.slice(src.captures.items);
    const start: u32 = @intCast(dst.captures.items.len);
    try dst.captures.ensureUnusedCapacity(allocator, src_caps.len);
    for (src_caps) |slot| dst.captures.appendAssumeCapacity(slot + slot_offset);
    return .{
        .func_index = expr.func_index,
        .captures = .{ .start = start, .len = @intCast(src_caps.len) },
    };
}

fn spliceNode(
    dst: *Plan,
    allocator: std.mem.Allocator,
    src: *const Plan,
    node_id: NodeId,
    slot_offset: InputSlot,
) std.mem.Allocator.Error!NodeId {
    const origin = src.origins.items[node_id];
    const copied: Node = switch (src.nodes.items[node_id]) {
        .scan => |s| .{ .scan = .{
            .input = s.input + slot_offset,
            .table_ty = s.table_ty,
            .needed_cols = s.needed_cols,
        } },
        .filter => |f| .{ .filter = .{
            .input = try spliceNode(dst, allocator, src, f.input, slot_offset),
            .predicate = try copyRowExpr(dst, allocator, src, f.predicate, slot_offset),
        } },
        .map => |m| .{ .map = .{
            .input = try spliceNode(dst, allocator, src, m.input, slot_offset),
            .func = try copyRowExpr(dst, allocator, src, m.func, slot_offset),
            .result_ty = m.result_ty,
        } },
        .project => |p| blk: {
            const input = try spliceNode(dst, allocator, src, p.input, slot_offset);
            const src_cols = p.cols.slice(src.project_cols.items);
            const start: u32 = @intCast(dst.project_cols.items.len);
            var tmp = try std.ArrayList(ProjectCol).initCapacity(allocator, src_cols.len);
            defer tmp.deinit(allocator);
            for (src_cols) |c| {
                const deps = try dst.addDeps(allocator, c.deps.slice(src.deps.items));
                tmp.appendAssumeCapacity(.{
                    .out_slot = c.out_slot,
                    .value = switch (c.value) {
                        .pick => |slot| .{ .pick = slot },
                        .expr => |e| .{ .expr = try copyRowExpr(dst, allocator, src, e, slot_offset) },
                    },
                    .deps = deps,
                    .presentation = if (c.presentation == no_input) no_input else c.presentation + slot_offset,
                });
            }
            try dst.project_cols.appendSlice(allocator, tmp.items);
            break :blk .{ .project = .{
                .input = input,
                .cols = .{ .start = start, .len = @intCast(src_cols.len) },
                .result_ty = p.result_ty,
            } };
        },
        .project_row => |p| .{ .project_row = .{
            .input = try spliceNode(dst, allocator, src, p.input, slot_offset),
            .func = try copyRowExpr(dst, allocator, src, p.func, slot_offset),
            .result_ty = p.result_ty,
        } },
        .sort => |s| blk: {
            const input = try spliceNode(dst, allocator, src, s.input, slot_offset);
            const src_keys = s.keys.slice(src.sort_keys.items);
            var tmp = try std.ArrayList(SortKey).initCapacity(allocator, src_keys.len);
            defer tmp.deinit(allocator);
            for (src_keys) |k| {
                tmp.appendAssumeCapacity(.{
                    .expr = try copyRowExpr(dst, allocator, src, k.expr, slot_offset),
                    .dt = k.dt,
                    .descending = k.descending,
                });
            }
            break :blk .{ .sort = .{
                .input = input,
                .keys = try dst.addSortKeys(allocator, tmp.items),
                .needed_cols = s.needed_cols,
            } };
        },
        .aggregate => |a| .{ .aggregate = .{
            .input = try spliceNode(dst, allocator, src, a.input, slot_offset),
            .value = if (a.value) |e| try copyRowExpr(dst, allocator, src, e, slot_offset) else null,
            .reducer = a.reducer,
            .dt = a.dt,
            .result_ty = a.result_ty,
        } },
        .group => |g| blk: {
            const input = try spliceNode(dst, allocator, src, g.input, slot_offset);
            const src_fields = g.fields.slice(src.group_fields.items);
            var tmp = try std.ArrayList(GroupField).initCapacity(allocator, src_fields.len);
            defer tmp.deinit(allocator);
            for (src_fields) |field| {
                tmp.appendAssumeCapacity(switch (field) {
                    .key => |e| .{ .key = try copyRowExpr(dst, allocator, src, e, slot_offset) },
                    .aggregate => |ag| .{ .aggregate = .{
                        .value = if (ag.value) |e| try copyRowExpr(dst, allocator, src, e, slot_offset) else null,
                        .reducer = ag.reducer,
                        .dt = ag.dt,
                    } },
                    .nest => .nest,
                });
            }
            break :blk .{ .group = .{
                .input = input,
                .fields = try dst.addGroupFields(allocator, tmp.items),
                .row_ty = g.row_ty,
            } };
        },
        .running => |r| blk: {
            const input = try spliceNode(dst, allocator, src, r.input, slot_offset);
            const src_fields = r.fields.slice(src.running_fields.items);
            var ftmp = try std.ArrayList(RunningField).initCapacity(allocator, src_fields.len);
            defer ftmp.deinit(allocator);
            for (src_fields) |field| {
                ftmp.appendAssumeCapacity(switch (field) {
                    .keep => .keep,
                    .aggregate => |ag| .{ .aggregate = .{
                        .value = if (ag.value) |e| try copyRowExpr(dst, allocator, src, e, slot_offset) else null,
                        .reducer = ag.reducer,
                        .dt = ag.dt,
                        .offset = ag.offset,
                    } },
                });
            }
            const src_keys = r.keys.slice(src.key_exprs.items);
            var ktmp = try std.ArrayList(KeyExpr).initCapacity(allocator, src_keys.len);
            defer ktmp.deinit(allocator);
            for (src_keys) |k| {
                ktmp.appendAssumeCapacity(.{
                    .expr = try copyRowExpr(dst, allocator, src, k.expr, slot_offset),
                    .dt = k.dt,
                });
            }
            break :blk .{ .running = .{
                .input = input,
                .fields = try dst.addRunningFields(allocator, ftmp.items),
                .keys = try dst.addKeyExprs(allocator, ktmp.items),
                .row_ty = r.row_ty,
            } };
        },
        .distinct => |d| .{ .distinct = .{
            .input = try spliceNode(dst, allocator, src, d.input, slot_offset),
            .result_ty = d.result_ty,
        } },
        .join => |j| .{ .join = .{
            .left = try spliceNode(dst, allocator, src, j.left, slot_offset),
            .right = try spliceNode(dst, allocator, src, j.right, slot_offset),
            .keys = try dst.addJoinKeys(allocator, j.keys.slice(src.join_keys.items)),
            .lookup = j.lookup,
            .sub_row = j.sub_row,
            .result_row = j.result_row,
            .left_row = j.left_row,
            .right_row = j.right_row,
            .needed_cols = j.needed_cols,
        } },
    };
    return dst.addNode(allocator, copied, origin);
}

test "plan clone, splice, hash, and format round-trip" {
    const allocator = std.testing.allocator;
    var p1: Plan = .{ .input_count = 2 };
    defer p1.deinit(allocator);
    const scan = try p1.addNode(allocator, .{ .scan = .{ .input = 0, .table_ty = .int } }, .root);
    const caps = try p1.addCaptures(allocator, &.{1});
    p1.root = try p1.addNode(allocator, .{ .filter = .{
        .input = scan,
        .predicate = .{ .func_index = 3, .captures = caps },
    } }, .root);

    var p2 = try p1.clone(allocator);
    defer p2.deinit(allocator);

    var h1 = std.hash.Wyhash.init(0);
    p1.hash(&h1);
    var h2 = std.hash.Wyhash.init(0);
    p2.hash(&h2);
    try std.testing.expectEqual(h1.final(), h2.final());

    // Splice p1 into a parent plan with input slot offset 5.
    var combined: Plan = .{ .input_count = 7 };
    defer combined.deinit(allocator);
    const spliced = try spliceSubplan(&combined, allocator, &p1, 5);
    combined.root = spliced;
    try std.testing.expectEqual(@as(InputSlot, 5), combined.nodes.items[combined.nodes.items[spliced].filter.input].scan.input);
    try std.testing.expectEqual(@as(InputSlot, 6), combined.nodes.items[spliced].filter.predicate.captures.slice(combined.captures.items)[0]);

    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    try combined.format(&buf.writer);
    try std.testing.expect(std.mem.find(u8, buf.written(), "filter f3(in6)") != null);
    try std.testing.expect(std.mem.find(u8, buf.written(), "scan in5") != null);
}
