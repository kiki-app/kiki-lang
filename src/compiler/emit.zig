//! Bytecode emission stage.

const std = @import("std");

const const_bake = @import("const_bake.zig");
const diagnostic = @import("diagnostic.zig");
const regalloc = @import("regalloc.zig");
const bytecode = @import("../runtime/bytecode.zig");
const native_mod = @import("../runtime/native.zig");
const obj_mod = @import("../runtime/object.zig");
const ssa = @import("../ir/ssa.zig");
const module_mod = @import("module.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId = module_mod.none,
    types: *const type_table.Table,
    symbols: *const symbol_table.Table,
    program: *const ssa.Program,
};

pub const Output = struct {
    prototypes: []*bytecode.Prototype,
    diagnostics: diagnostic.List = .empty,

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        self.diagnostics.deinit(allocator);
        bytecode.Prototype.freeSlice(allocator, self.prototypes);
        self.* = undefined;
    }
};

/// Strongly connected components of the `.closure` dependency graph in reverse topological order
/// (every child SCC appears before any parent SCC that references it). Singleton SCCs are ordinary
/// functions; multi-member SCCs are mutually recursive lambda cycles emitted under a shared
/// `ProtoGroup` so intra-cycle closure references create no refcount cycles.
const SccPlan = struct {
    members: []usize,
    ranges: []Range,
    scc_ids: []u32,

    const Range = struct { start: usize, len: usize };

    fn deinit(self: SccPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.members);
        allocator.free(self.ranges);
        allocator.free(self.scc_ids);
    }
};

fn computeClosureSccs(allocator: std.mem.Allocator, funcs: []const ssa.Function) error{OutOfMemory}!SccPlan {
    const n = funcs.len;
    const disc = try allocator.alloc(?u32, n);
    defer allocator.free(disc);
    @memset(disc, null);
    const low = try allocator.alloc(u32, n);
    defer allocator.free(low);
    const on_stack = try allocator.alloc(bool, n);
    defer allocator.free(on_stack);
    @memset(on_stack, false);

    var tarjan_stack: std.ArrayList(usize) = .empty;
    defer tarjan_stack.deinit(allocator);

    var members: std.ArrayList(usize) = .empty;
    errdefer members.deinit(allocator);
    var ranges: std.ArrayList(SccPlan.Range) = .empty;
    errdefer ranges.deinit(allocator);
    const scc_ids = try allocator.alloc(u32, n);
    errdefer allocator.free(scc_ids);
    @memset(scc_ids, 0);

    const Frame = struct { node: usize, op_idx: usize };
    var work: std.ArrayList(Frame) = .empty;
    defer work.deinit(allocator);

    var timer: u32 = 0;
    for (0..n) |root| {
        if (disc[root] != null) continue;
        disc[root] = timer;
        low[root] = timer;
        timer += 1;
        on_stack[root] = true;
        try tarjan_stack.append(allocator, root);
        try work.append(allocator, .{ .node = root, .op_idx = 0 });

        while (work.items.len > 0) {
            const top = &work.items[work.items.len - 1];
            const u = top.node;
            const codes = funcs[u].codes.items;
            var descended = false;
            while (top.op_idx < codes.len) {
                const op = codes[top.op_idx];
                top.op_idx += 1;
                if (op.tag != .closure) continue;
                const v: usize = op.funcIndex();
                if (v == u or v >= n) continue;
                if (disc[v] == null) {
                    disc[v] = timer;
                    low[v] = timer;
                    timer += 1;
                    on_stack[v] = true;
                    try tarjan_stack.append(allocator, v);
                    try work.append(allocator, .{ .node = v, .op_idx = 0 });
                    descended = true;
                    break;
                } else if (on_stack[v]) {
                    low[u] = @min(low[u], disc[v].?);
                }
            }
            if (descended) continue;

            _ = work.pop();
            if (work.items.len > 0) {
                const parent = work.items[work.items.len - 1].node;
                low[parent] = @min(low[parent], low[u]);
            }
            if (low[u] == disc[u].?) {
                const start = members.items.len;
                const scc_id: u32 = @intCast(ranges.items.len);
                while (true) {
                    const w = tarjan_stack.pop().?;
                    on_stack[w] = false;
                    scc_ids[w] = scc_id;
                    try members.append(allocator, w);
                    if (w == u) break;
                }
                try ranges.append(allocator, .{ .start = start, .len = members.items.len - start });
            }
        }
    }

    return .{
        .members = try members.toOwnedSlice(allocator),
        .ranges = try ranges.toOwnedSlice(allocator),
        .scc_ids = scc_ids,
    };
}

const FailReason = enum { unsupported_query, cell_too_large };
const EmitError = error{ OutOfMemory, UnsupportedFieldType, UnsupportedQuery, CellTooLarge };

/// Appends a durable heap object to `owned_objects`, releasing it immediately if `append` OOMs.
fn ownDurable(allocator: std.mem.Allocator, owned_objects: *std.ArrayList(u64), ptr: anytype) error{OutOfMemory}!void {
    errdefer obj_mod.release(ptr, allocator);
    try owned_objects.append(allocator, obj_mod.intFromPtr(ptr));
}

/// Accumulates descriptors and their flat payload pools for one `Prototype`.
const DescPool = struct {
    descriptors: std.ArrayList(bytecode.OpDesc) = .empty,
    regs: std.ArrayList(bytecode.Register) = .empty,
    table_cols: std.ArrayList(bytecode.TableColRegs) = .empty,
    u32s: std.ArrayList(u32) = .empty,

    fn deinit(self: *DescPool, allocator: std.mem.Allocator) void {
        self.descriptors.deinit(allocator);
        self.regs.deinit(allocator);
        self.table_cols.deinit(allocator);
        self.u32s.deinit(allocator);
    }

    fn pushMappedRegs(
        self: *DescPool,
        allocator: std.mem.Allocator,
        reg: []const bytecode.Register,
        values: []const ssa.ValueId,
    ) error{ OutOfMemory, CellTooLarge }!bytecode.DescRange(bytecode.Register) {
        const start = std.math.cast(u32, self.regs.items.len) orelse return error.CellTooLarge;
        const len = std.math.cast(u16, values.len) orelse return error.CellTooLarge;
        try self.regs.ensureUnusedCapacity(allocator, values.len);
        for (values) |v| self.regs.appendAssumeCapacity(reg[v]);
        return .{ .start = start, .len = len };
    }

    fn pushMappedRegSlices(
        self: *DescPool,
        allocator: std.mem.Allocator,
        reg: []const bytecode.Register,
        groups: []const []const ssa.ValueId,
    ) error{ OutOfMemory, CellTooLarge }!bytecode.DescRange(bytecode.Register) {
        const start = std.math.cast(u32, self.regs.items.len) orelse return error.CellTooLarge;
        var total: usize = 0;
        for (groups) |g| total += g.len;
        const len = std.math.cast(u16, total) orelse return error.CellTooLarge;
        try self.regs.ensureUnusedCapacity(allocator, total);
        for (groups) |g| {
            for (g) |v| self.regs.appendAssumeCapacity(reg[v]);
        }
        return .{ .start = start, .len = len };
    }

    fn pushU32s(
        self: *DescPool,
        allocator: std.mem.Allocator,
        items: []const u32,
    ) error{ OutOfMemory, CellTooLarge }!bytecode.DescRange(u32) {
        const start = std.math.cast(u32, self.u32s.items.len) orelse return error.CellTooLarge;
        const len = std.math.cast(u16, items.len) orelse return error.CellTooLarge;
        try self.u32s.appendSlice(allocator, items);
        return .{ .start = start, .len = len };
    }

    fn emitOpIndex(
        self: *DescPool,
        allocator: std.mem.Allocator,
        codes: *std.ArrayList(bytecode.Code),
        tag: bytecode.Code.Tag,
        target: bytecode.Register,
        desc: bytecode.OpDesc,
    ) error{ OutOfMemory, CellTooLarge }!u32 {
        const index = std.math.cast(u32, self.descriptors.items.len) orelse return error.CellTooLarge;
        try self.descriptors.append(allocator, desc);
        try codes.append(allocator, bytecode.Code.au32(tag, target, index));
        return index;
    }

    fn emitOp(
        self: *DescPool,
        allocator: std.mem.Allocator,
        codes: *std.ArrayList(bytecode.Code),
        tag: bytecode.Code.Tag,
        target: bytecode.Register,
        desc: bytecode.OpDesc,
    ) error{ OutOfMemory, CellTooLarge }!void {
        _ = try self.emitOpIndex(allocator, codes, tag, target, desc);
    }
};

fn emitNativeCall(
    allocator: std.mem.Allocator,
    codes: *std.ArrayList(bytecode.Code),
    native_id: u16,
    target: bytecode.Register,
    arg_regs: []const bytecode.Register,
    scratch_base: u32,
    max_scratch: *u32,
) error{OutOfMemory}!void {
    for (arg_regs, 0..) |arg_reg, idx| {
        try codes.append(allocator, .{
            .tag = .move,
            .a = @intCast(scratch_base + idx),
            .b = arg_reg,
        });
    }
    max_scratch.* = @max(max_scratch.*, @as(u32, @intCast(arg_regs.len)));
    try codes.append(allocator, bytecode.Code.abc(.@"call-native", target, @intCast(scratch_base), native_id));
}

pub fn run(input: Input) !Output {
    var prototypes: std.ArrayList(*bytecode.Prototype) = .empty;
    errdefer {
        for (prototypes.items) |p| p.release(input.allocator);
        prototypes.deinit(input.allocator);
    }

    var diagnostics: diagnostic.List = .empty;
    errdefer diagnostics.deinit(input.allocator);

    const funcs = input.program.functions.items;
    const protos = try input.allocator.alloc(?*bytecode.Prototype, funcs.len);
    defer input.allocator.free(protos);
    @memset(protos, null);

    const reasons = try input.allocator.alloc(?FailReason, funcs.len);
    defer input.allocator.free(reasons);
    @memset(reasons, null);

    // Each singleton proto (or shared ProtoGroup for a mutually recursive cycle) starts with one
    // creator reference in `creator_handles`; emitFunction retains one per external parent that
    // lists it as a child, and the top-level loop retains one per cell. Releasing every handle
    // here drops the creator references: freeing orphans and leaving each surviving proto owned
    // by its parents and/or the returned cell list.
    var creator_handles: std.ArrayList(*bytecode.Prototype) = .empty;
    defer {
        for (creator_handles.items) |proto| proto.release(input.allocator);
        creator_handles.deinit(input.allocator);
    }

    const capture_counts = try input.allocator.alloc(u16, funcs.len);
    defer input.allocator.free(capture_counts);
    @memset(capture_counts, 0);
    for (funcs) |*f| {
        for (f.codes.items) |op| {
            if (op.tag != .closure) continue;
            const child_index = op.funcIndex();
            const cap_len = op.extra(f).len;
            if (cap_len == 0) continue;
            const count = std.math.cast(u16, cap_len) orelse {
                reasons[child_index] = .cell_too_large;
                continue;
            };
            if (capture_counts[child_index] == 0) {
                capture_counts[child_index] = count;
            } else {
                std.debug.assert(capture_counts[child_index] == count);
            }
        }
    }

    const plan = try computeClosureSccs(input.allocator, funcs);
    defer plan.deinit(input.allocator);

    for (plan.ranges) |range| {
        const group_members = plan.members[range.start..][0..range.len];
        if (group_members.len == 1) {
            const index = group_members[0];
            if (reasons[index] != null) continue;
            if (emitFunction(input, &funcs[index], index, capture_counts[index], protos, reasons, plan.scc_ids, null)) |proto| {
                protos[index] = proto;
                creator_handles.append(input.allocator, proto) catch |err| {
                    protos[index] = null;
                    proto.release(input.allocator);
                    return err;
                };
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedQuery => reasons[index] = .unsupported_query,
                error.CellTooLarge, error.UnsupportedFieldType => reasons[index] = .cell_too_large,
            }
            continue;
        }

        // Pre-allocate empty shells owned by one ProtoGroup so mutually recursive members can
        // reference each other's prototype pointers during emission without refcount cycles.
        const group = try input.allocator.create(bytecode.ProtoGroup);
        const group_protos = input.allocator.alloc(*bytecode.Prototype, group_members.len) catch |err| {
            input.allocator.destroy(group);
            return err;
        };
        var built: usize = 0;
        errdefer {
            for (group_protos[0..built]) |p| input.allocator.destroy(p);
            input.allocator.free(group_protos);
            input.allocator.destroy(group);
        }
        for (group_members, 0..) |_, slot| {
            const shell = try input.allocator.create(bytecode.Prototype);
            shell.* = .{
                .name = &.{},
                .code = &.{},
                .constants = &.{},
                .source_map = &.{},
                .max_registers = 0,
                .num_params = 0,
                .group = group,
            };
            group_protos[slot] = shell;
            built += 1;
        }
        group.* = .{ .protos = group_protos, .refs = 1 };
        for (group_members, group_protos) |index, shell| {
            protos[index] = shell;
        }
        try creator_handles.append(input.allocator, group_protos[0]);

        var group_fail: ?FailReason = null;
        for (group_members, group_protos) |index, shell| {
            if (reasons[index]) |existing| {
                group_fail = existing;
                break;
            }
            _ = emitFunction(input, &funcs[index], index, capture_counts[index], protos, reasons, plan.scc_ids, shell) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedQuery => {
                    group_fail = .unsupported_query;
                    break;
                },
                error.CellTooLarge, error.UnsupportedFieldType => {
                    group_fail = .cell_too_large;
                    break;
                },
            };
        }
        if (group_fail) |reason| {
            for (group_members) |index| {
                protos[index] = null;
                reasons[index] = reason;
            }
        }
    }
    for (funcs, 0..) |func, index| {
        if (func.owner == .lambda) continue;
        if (protos[index] == null) {
            try diagnostics.append(input.allocator, .{
                .stage = .emit,
                .severity = .@"error",
                .owner = .{ .module = input.module },
                .code = switch (reasons[index] orelse .cell_too_large) {
                    .unsupported_query => .unsupported_query,
                    .cell_too_large => .cell_too_large,
                },
                .location = .{ .module = input.module, .atom = func.owner.cell.atom },
            });
        }
    }

    for (funcs, 0..) |func, i| {
        if (func.owner == .lambda) continue;
        if (protos[i]) |proto| {
            try prototypes.append(input.allocator, proto);
            proto.retain(); // the returned cell list now holds a reference
        }
    }

    return .{
        .prototypes = try prototypes.toOwnedSlice(input.allocator),
        .diagnostics = diagnostics,
    };
}

/// Emits one SSA function into a prototype. Returns `error.UnsupportedQuery` when an unlowered
/// relational op survives (directly or in a child closure), or `error.CellTooLarge` when
/// register, constant-pool, or jump-offset limits are exceeded.
fn emitFunction(
    input: Input,
    func: *const ssa.Function,
    func_index: usize,
    capture_count: u16,
    protos: []?*bytecode.Prototype,
    reasons: []const ?FailReason,
    scc_ids: []const u32,
    target_proto: ?*bytecode.Prototype,
) EmitError!*bytecode.Prototype {
    // Reject unlowered relational ops before register allocation so large unlowered queries
    // report `.unsupported_query` instead of `.cell_too_large`.
    for (func.codes.items) |op| {
        if (op.tag == .exec_plan) return error.UnsupportedQuery;
    }
    const ra = (try regalloc.allocate(input.allocator, func)) orelse return error.CellTooLarge;
    defer input.allocator.free(ra.map);
    const reg = ra.map;
    const extra_regs = (try extraRegisters(func, input.types));
    if (@as(usize, ra.count) + extra_regs > bytecode.max_registers_limit) {
        return error.CellTooLarge;
    }

    var codes: std.ArrayList(bytecode.Code) = .empty;
    defer codes.deinit(input.allocator);

    var local_constants: ConstantPool = .{};
    defer local_constants.deinit(input.allocator);

    var string_constants: StringPool = .{};
    defer string_constants.deinit(input.allocator);

    var owned_objects: std.ArrayList(u64) = .empty;
    defer {
        for (owned_objects.items) |bits| {
            obj_mod.release(obj_mod.ptrFromInt(*anyopaque, bits), input.allocator);
        }
        owned_objects.deinit(input.allocator);
    }

    var desc_pool: DescPool = .{};
    defer desc_pool.deinit(input.allocator);

    var read_slots: SlotSet = .{};
    defer read_slots.deinit(input.allocator);

    var write_slots: SlotSet = .{};
    defer write_slots.deinit(input.allocator);

    var object_slots: SlotSet = .{};
    defer object_slots.deinit(input.allocator);

    var source_map: std.ArrayList(bytecode.SourceMap) = .empty;
    defer source_map.deinit(input.allocator);

    var ip_by_op: std.ArrayList(u32) = .empty;
    defer ip_by_op.deinit(input.allocator);

    var jump_patches: std.ArrayList(JumpPatch) = .empty;
    defer jump_patches.deinit(input.allocator);

    var pending_handles: std.ArrayList(PendingHandle) = .empty;
    defer pending_handles.deinit(input.allocator);

    var children: std.ArrayList(*bytecode.Prototype) = .empty;
    defer children.deinit(input.allocator);

    var child_indices: std.ArrayList(usize) = .empty;
    defer child_indices.deinit(input.allocator);

    const scratch_base: u32 = ra.count;
    var max_scratch: u32 = 0;
    var result_is_object = false;

    // Params arrive in r0..P-1 per the call convention; since r0 is free, entry parameters
    // normally map 1:1 and emitParallelCopy emits nothing.
    const num_params = func.blockArgCount(0);
    if (num_params > bytecode.max_registers_limit) return error.CellTooLarge;
    if (num_params > 0) {
        const pairs = try input.allocator.alloc(regalloc.CopyPair, num_params);
        defer input.allocator.free(pairs);
        for (0..num_params) |param| {
            pairs[param] = .{ .src = @intCast(param), .dst = reg[param] };
        }
        if (try regalloc.emitParallelCopy(input.allocator, &codes, pairs, scratch_base)) {
            max_scratch = @max(max_scratch, 1);
        }
    }

    for (func.codes.items, 0..) |op, op_index| {
        const target: bytecode.Register = reg[op_index];
        const ip: u32 = @intCast(codes.items.len);
        try ip_by_op.append(input.allocator, ip);
        switch (op.tag) {
            .arg => {},
            .exec_plan => return error.UnsupportedQuery,
            .make_presentation => {
                try codes.append(input.allocator, .{
                    .tag = .move,
                    .a = @intCast(scratch_base),
                    .b = reg[op.a],
                });
                for (op.extra(func), 0..) |value, index| {
                    try codes.append(input.allocator, .{
                        .tag = .move,
                        .a = @intCast(scratch_base + 1 + index),
                        .b = reg[value],
                    });
                }
                max_scratch = @max(max_scratch, @as(u32, @intCast(1 + op.c)));
                try codes.append(input.allocator, .{
                    .tag = .@"make-presentation",
                    .a = target,
                    .b = @intCast(scratch_base),
                    .c = std.math.cast(u16, op.c) orelse return error.CellTooLarge,
                });
            },
            .merge_presentation => try emitNativeCall(
                input.allocator,
                &codes,
                comptime native_mod.lookupShort("__merge_presentation").?,
                target,
                &.{ reg[op.a], reg[op.b] },
                scratch_base,
                &max_scratch,
            ),
            .without_seat => try emitNativeCall(
                input.allocator,
                &codes,
                comptime native_mod.lookupShort("__without_seat").?,
                target,
                &.{reg[op.a]},
                scratch_base,
                &max_scratch,
            ),
            // The column data-plane ops emit straight to their runtime instructions: no morsel
            // pass, no Column<->Vector bridges; the runtime materializes chunks (see vm.zig).
            .col_compact => try codes.append(input.allocator, .{
                .tag = .@"col-compact",
                .a = target,
                .b = reg[op.pair().first],
                .c = reg[op.pair().second],
            }),
            .col_gather => try codes.append(input.allocator, .{
                .tag = .@"col-gather",
                .a = target,
                .b = reg[op.pair().first],
                .c = reg[op.pair().second],
            }),
            .col_take => try codes.append(input.allocator, .{
                .tag = .@"col-take",
                .a = target,
                .b = reg[op.pair().first],
                .c = reg[op.pair().second],
            }),
            .col_match => {
                const m = op.colMatch(func);
                const key_count = std.math.cast(u16, m.sorted_keys.len) orelse return error.CellTooLarge;
                const regs = try desc_pool.pushMappedRegSlices(input.allocator, reg, &.{ m.sorted_keys, m.probe_keys });
                try desc_pool.emitOp(input.allocator, &codes, .@"col-match", target, .{
                    .col_match = .{ .regs = regs, .key_count = key_count },
                });
            },
            .col_coalesce => try codes.append(input.allocator, bytecode.Code.abcAux(
                .@"col-coalesce",
                @truncate(op.data),
                target,
                reg[op.pair().first],
                reg[op.pair().second],
            )),
            .table_column_meta => try codes.append(input.allocator, bytecode.Code.abcAux(
                .@"table-column-meta",
                @backingInt(op.tableColumnMetaLane()),
                target,
                reg[op.operand()],
                std.math.cast(u16, op.tableColumnMetaIndex()) orelse return error.CellTooLarge,
            )),
            .table_apply => try codes.append(input.allocator, bytecode.Code.abcAux(
                .@"table-apply",
                bytecode.Code.dtFlagAux(@fromBackingInt(@as(u8, @truncate(op.data))), ((op.data >> 8) & 1) != 0),
                target,
                reg[op.pair().first],
                reg[op.pair().second],
            )),
            .table_from_records => {
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, op.typeId());
                try ownDurable(input.allocator, &owned_objects, schema);
                try desc_pool.emitOp(input.allocator, &codes, .@"table-from-records", target, .{
                    .table_from_records = .{
                        .schema = schema,
                        .records = reg[op.a],
                        .row_keys = reg[op.b],
                    },
                });
            },
            .reshape_pivot => {
                const p = op.pivot(func);
                const keys = try desc_pool.pushU32s(input.allocator, p.keys);
                try desc_pool.emitOp(input.allocator, &codes, .@"reshape-pivot", target, .{
                    .reshape_pivot = .{
                        .table = reg[p.table],
                        .keys = keys,
                        .axis = p.axis,
                        .value = p.value,
                        .reducer = p.reducer,
                        .dt = p.dt,
                    },
                });
            },
            .reshape_unpivot => {
                const u = op.unpivot(func);
                const row_ty = input.types.tableRow(u.result_ty).?;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, row_ty);
                try ownDurable(input.allocator, &owned_objects, schema);
                const indexes = try desc_pool.pushU32s(input.allocator, u.indexes);
                try desc_pool.emitOp(input.allocator, &codes, .@"reshape-unpivot", target, .{
                    .reshape_unpivot = .{
                        .schema = schema,
                        .table = reg[u.table],
                        .indexes = indexes,
                        .key_count = @intCast(u.key_count),
                    },
                });
            },
            .col_reduce => {
                const meta = op.reduceMeta();
                try desc_pool.emitOp(input.allocator, &codes, .@"col-reduce", target, .{
                    .col_reduce = .{
                        .col = reg[op.operand()],
                        .reducer = meta.reducer,
                        .dt = meta.dt,
                        .count_mode = meta.count,
                    },
                });
            },
            .col_segment => {
                const keys = try desc_pool.pushMappedRegs(input.allocator, reg, op.extra(func));
                try desc_pool.emitOp(input.allocator, &codes, .@"col-segment", target, .{
                    .col_segment = keys,
                });
            },
            .col_reduce_seg, .col_scan_seg => {
                const meta = op.reduceMeta();
                const is_shift = meta.reducer == .lag or meta.reducer == .lead;
                const seg: bytecode.SegReduceDesc = .{
                    .values = reg[op.pair().first],
                    .starts = reg[op.pair().second],
                    .reducer = meta.reducer,
                    .dt = meta.dt,
                    .count_mode = if (is_shift) .rows else meta.count,
                    .offset = if (is_shift) @intCast(meta.offset) else 0,
                };
                if (op.tag == .col_reduce_seg) {
                    try desc_pool.emitOp(input.allocator, &codes, .@"col-reduce-seg", target, .{ .col_reduce_seg = seg });
                } else {
                    try desc_pool.emitOp(input.allocator, &codes, .@"col-scan-seg", target, .{ .col_scan_seg = seg });
                }
            },
            .col_nest => {
                const n = op.nest(func);
                const cols = n.columns;
                const col_count = std.math.cast(u16, cols.len) orelse return error.CellTooLarge;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, n.sub_row);
                try ownDurable(input.allocator, &owned_objects, schema);
                const regs = try desc_pool.pushMappedRegSlices(input.allocator, reg, &.{ cols, n.programs });
                try desc_pool.emitOp(input.allocator, &codes, .@"col-nest", target, .{
                    .col_nest = .{
                        .schema = schema,
                        .starts = reg[n.starts],
                        .regs = regs,
                        .col_count = col_count,
                    },
                });
            },
            .col_nest_join => {
                const n = op.nestJoin(func);
                const cols = n.columns;
                const col_count = std.math.cast(u16, cols.len) orelse return error.CellTooLarge;
                const key_count = std.math.cast(u16, n.sorted_keys.len) orelse return error.CellTooLarge;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, n.sub_row);
                try ownDurable(input.allocator, &owned_objects, schema);
                const regs = try desc_pool.pushMappedRegSlices(input.allocator, reg, &.{ cols, n.programs, n.sorted_keys, n.probe_keys });
                try desc_pool.emitOp(input.allocator, &codes, .@"col-nest-join", target, .{
                    .col_nest_join = .{
                        .schema = schema,
                        .regs = regs,
                        .col_count = col_count,
                        .key_count = key_count,
                    },
                });
            },
            .flatten => {
                const f = op.flatten();
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, f.row);
                try ownDurable(input.allocator, &owned_objects, schema);
                try desc_pool.emitOp(input.allocator, &codes, .@"flatten-table", target, .{
                    .flatten_table = .{
                        .schema = schema,
                        .table = reg[f.table],
                        .nest_index = f.nest_index,
                    },
                });
            },
            .parse_table => {
                const row_ty = input.types.tableRow(op.typeId()).?;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, row_ty);
                try ownDurable(input.allocator, &owned_objects, schema);
                try desc_pool.emitOp(input.allocator, &codes, .@"parse-table", target, .{
                    .parse_table = .{
                        .schema = schema,
                        .bytes = reg[op.operand()],
                        .format = @intCast(op.c),
                        .dynamic = op.b != 0,
                    },
                });
            },
            .col_order => {
                const keys = try desc_pool.pushMappedRegs(input.allocator, reg, op.extra(func));
                try desc_pool.emitOp(input.allocator, &codes, .@"col-order", target, .{
                    .col_order = .{
                        .keys = keys,
                        .descending = op.descendingMask(),
                    },
                });
            },
            .select => {
                const s = op.ternary();
                try desc_pool.emitOp(input.allocator, &codes, .select, target, .{
                    .select = .{
                        .cond = reg[s.first],
                        .then_reg = reg[s.second],
                        .else_reg = reg[s.third],
                        .dt = selectDataType(input.types, func.types.items[op_index]),
                    },
                });
            },
            .make_table_cols => {
                const derived = op.cols(func);
                const cols = derived.values;
                // The row count reads from the first column; the checker rejects a table
                // with none, so one surviving here is skipped rather than miscompiled.
                if (cols.len == 0) return error.CellTooLarge;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, op.typeId());
                try ownDurable(input.allocator, &owned_objects, schema);
                const start = std.math.cast(u32, desc_pool.table_cols.items.len) orelse return error.CellTooLarge;
                const len = std.math.cast(u16, cols.len) orelse return error.CellTooLarge;
                try desc_pool.table_cols.ensureUnusedCapacity(input.allocator, cols.len);
                for (0..cols.len) |i| {
                    desc_pool.table_cols.appendAssumeCapacity(.{
                        .value = reg[cols[i]],
                        .key = reg[derived.column_keys[i]],
                        .presentation = reg[derived.column_presentations[i]],
                    });
                }
                try desc_pool.emitOp(input.allocator, &codes, .@"make-table", target, .{
                    .make_table = .{
                        .schema = schema,
                        .row_keys = reg[derived.row_keys],
                        .lineage_source = reg[derived.lineage_source],
                        .cols = .{ .start = start, .len = len },
                    },
                });
            },
            .get_slot => {
                const slot = op.slot();
                try addSlot(input.allocator, &read_slots, slot);
                try codes.append(input.allocator, bytecode.Code.au32(.@"load-slot", target, slot));
            },
            .set_slot => {
                const slot = op.slot();
                try addSlot(input.allocator, &write_slots, slot);
                if (ssa.regClass(input.types, func.types.items[op.operand()]).isObject()) {
                    try addSlot(input.allocator, &object_slots, slot);
                }
                try codes.append(input.allocator, bytecode.Code.au32(.@"store-slot", reg[op.operand()], slot));
            },
            .const_val => {
                const index = try addConstant(input.allocator, &local_constants, op.literalBits());
                try codes.append(input.allocator, bytecode.Code.au32(.@"const", target, index));
            },
            .const_str => {
                const index = try string_constants.add(input.allocator, input.symbols.name(op.symbol()));
                try codes.append(input.allocator, bytecode.Code.au32(.@"const-string", target, index));
            },
            .make_vector => {
                const vector = op.makeVector(func);
                const elems = vector.elements;
                const len_const = try addConstant(input.allocator, &local_constants, elems.len);
                try codes.append(input.allocator, bytecode.Code.au32(.@"const", @intCast(scratch_base + 1), len_const));
                try codes.append(input.allocator, bytecode.Code.abcAux(
                    .@"vec-alloc",
                    bytecode.Code.dtFlagAux(vector.dt, vector.nullable),
                    @intCast(scratch_base),
                    @intCast(scratch_base + 1),
                    0,
                ));
                for (elems, 0..) |elem, idx| {
                    const idx_const = try addConstant(input.allocator, &local_constants, idx);
                    try codes.append(input.allocator, bytecode.Code.au32(.@"const", @intCast(scratch_base + 1), idx_const));
                    try codes.append(input.allocator, .{
                        .tag = .set,
                        .a = @intCast(scratch_base),
                        .b = @intCast(scratch_base + 1),
                        .c = reg[elem],
                    });
                }
                max_scratch = @max(max_scratch, 2);
                try codes.append(input.allocator, .{
                    .tag = .@"vec-seal",
                    .a = target,
                    .b = @intCast(scratch_base),
                });
            },
            .make_record => {
                const values = op.extra(func);
                if (values.len > 64) return error.CellTooLarge;
                const schema = try type_abi.buildRowSchema(input.types, input.allocator, op.typeId());
                try ownDurable(input.allocator, &owned_objects, schema);
                const fields = try desc_pool.pushMappedRegs(input.allocator, reg, values);
                try desc_pool.emitOp(input.allocator, &codes, .@"make-record", target, .{
                    .make_record = .{
                        .schema = schema,
                        .fields = fields,
                    },
                });
            },
            .get_field, .get_item, .get_row => {
                const a = op.access();
                if (std.math.cast(u16, a.index)) |imm| {
                    try codes.append(input.allocator, .{
                        .tag = if (op.tag == .get_row) .@"get-row-imm" else .@"get-imm",
                        .a = target,
                        .b = reg[a.receiver],
                        .c = imm,
                    });
                } else {
                    const index_const = try addConstant(input.allocator, &local_constants, a.index);
                    try codes.append(input.allocator, bytecode.Code.au32(.@"const", @intCast(scratch_base), index_const));
                    try codes.append(input.allocator, .{
                        .tag = if (op.tag == .get_row) .@"get-row" else .get,
                        .a = target,
                        .b = reg[a.receiver],
                        .c = @intCast(scratch_base),
                    });
                    max_scratch = @max(max_scratch, 1);
                }
            },
            .len => try codes.append(input.allocator, .{
                .tag = .len,
                .a = target,
                .b = reg[op.operand()],
            }),
            .get_at, .get_row_at => try codes.append(input.allocator, .{
                .tag = if (op.tag == .get_row_at) .@"get-row" else .get,
                .a = target,
                .b = reg[op.a],
                .c = reg[op.b],
            }),
            .vec_alloc => try codes.append(input.allocator, bytecode.Code.abcAux(
                .@"vec-alloc",
                bytecode.Code.dtFlagAux(@fromBackingInt(@as(u8, @truncate(op.data))), ((op.data >> 8) & 1) != 0),
                target,
                reg[op.a],
                0,
            )),
            // `set` may move the vector when a string grows its buffer, so the vector's own
            // register is the target it rewrites.
            .vec_set => try codes.append(input.allocator, .{
                .tag = .set,
                .a = reg[op.a],
                .b = reg[op.b],
                .c = reg[op.c],
            }),
            .vec_seal => try codes.append(input.allocator, .{
                .tag = .@"vec-seal",
                .a = target,
                .b = reg[op.operand()],
            }),
            .slice_tail => try codes.append(input.allocator, .{
                .tag = .@"slice-tail",
                .a = target,
                .b = reg[op.access().receiver],
                .c = std.math.cast(u16, op.access().index) orelse return error.CellTooLarge,
            }),
            .slice => try desc_pool.emitOp(input.allocator, &codes, .slice, target, .{
                .slice = .{
                    .receiver = reg[op.a],
                    .start = reg[op.b],
                    .end = reg[op.c],
                },
            }),
            .reverse => try codes.append(input.allocator, .{ .tag = .reverse, .a = target, .b = reg[op.a] }),
            .distinct => try codes.append(input.allocator, .{ .tag = .distinct, .a = target, .b = reg[op.a] }),
            .const_list => {
                const elem_ty = input.types.structural(op.typeId()).list;
                const pairs = op.literalPairs(func);
                const mask = op.literalNullMask(func);
                const nulls = try input.allocator.alloc(bool, pairs.len / 2);
                defer input.allocator.free(nulls);
                for (nulls, 0..) |*flag, index| flag.* = const_bake.maskIsNull(mask, index);
                const vec = try const_bake.buildConstVector(input.allocator, input.types, input.symbols, elem_ty, pairs, nulls);
                const column = try obj_mod.Column.fromVector(input.allocator, vec);
                try ownDurable(input.allocator, &owned_objects, column);
                const index = try addConstant(input.allocator, &local_constants, obj_mod.intFromPtr(column));
                try codes.append(input.allocator, bytecode.Code.au32(.@"const", target, index));
            },
            .const_table => {
                const table_ty = input.types.unfolded(op.typeId());
                const pairs = op.literalPairs(func);
                const row_ty = input.types.tableRow(table_ty).?;
                const fields_len = input.types.structural(row_ty).record.fields.len;
                if (fields_len == 0) return error.CellTooLarge;
                const roles = op.tableRoles();
                const tbl = try const_bake.buildConstTable(
                    input.allocator,
                    input.types,
                    input.symbols,
                    table_ty,
                    pairs,
                    op.literalNullMask(func),
                    op.tableRowKeys(func),
                    .literalWithRoles(input.module, @bitCast(func.origins.items[op_index]), roles.key_lineage, roles.owner_lineage),
                );
                try ownDurable(input.allocator, &owned_objects, tbl);
                const index = try addConstant(input.allocator, &local_constants, obj_mod.intFromPtr(tbl));
                try codes.append(input.allocator, bytecode.Code.au32(.@"const", target, index));
            },
            .make_table => {
                const payload = op.makeTable(func).cells;
                const row_ty = input.types.tableRow(op.typeId()).?;
                const rec = input.types.structural(row_ty).record;
                const column_count = rec.fields.len;
                if (column_count == 0) return error.CellTooLarge;
                const prebuilt_rows = op.makeTableFromColumns();
                const row_count: usize = if (prebuilt_rows) |rc| rc else payload.len / column_count;

                const schema = try type_abi.buildRowSchema(input.types, input.allocator, row_ty);
                try ownDurable(input.allocator, &owned_objects, schema);
                const row_keys = try const_bake.buildRowKeys(input.allocator, op.tableRowKeys(func));
                try ownDurable(input.allocator, &owned_objects, row_keys);

                const cols_range: bytecode.DescRange(bytecode.Register) = if (prebuilt_rows != null)
                    try desc_pool.pushMappedRegs(input.allocator, reg, payload[0..column_count])
                else blk: {
                    const row_count_const = try addConstant(input.allocator, &local_constants, row_count);
                    const staging: u32 = @intCast(scratch_base + column_count);
                    max_scratch = @max(max_scratch, @as(u32, @intCast(column_count + 2)));

                    const start = std.math.cast(u32, desc_pool.regs.items.len) orelse return error.CellTooLarge;
                    const len = std.math.cast(u16, column_count) orelse return error.CellTooLarge;
                    try desc_pool.regs.ensureUnusedCapacity(input.allocator, column_count);

                    for (0..column_count) |c| {
                        const field = rec.slotField(c);
                        const dt = type_abi.dataTypeFor(input.types, field.ty) orelse return error.UnsupportedFieldType;
                        const nullable = input.types.typeIsNullable(field.ty);
                        try codes.append(input.allocator, bytecode.Code.au32(.@"const", @intCast(staging + 1), row_count_const));
                        try codes.append(input.allocator, bytecode.Code.abcAux(
                            .@"vec-alloc",
                            bytecode.Code.dtFlagAux(dt, nullable),
                            @intCast(staging),
                            @intCast(staging + 1),
                            0,
                        ));
                        for (0..row_count) |r| {
                            const r_const = try addConstant(input.allocator, &local_constants, r);
                            try codes.append(input.allocator, bytecode.Code.au32(.@"const", @intCast(staging + 1), r_const));
                            try codes.append(input.allocator, .{
                                .tag = .set,
                                .a = @intCast(staging),
                                .b = @intCast(staging + 1),
                                .c = reg[payload[r * column_count + c]],
                            });
                        }
                        try codes.append(input.allocator, .{
                            .tag = .@"vec-seal",
                            .a = @intCast(scratch_base + c),
                            .b = @intCast(staging),
                        });
                        desc_pool.regs.appendAssumeCapacity(@intCast(scratch_base + c));
                    }
                    break :blk .{ .start = start, .len = len };
                };

                const roles = op.tableRoles();
                try desc_pool.emitOp(input.allocator, &codes, .@"make-table-literal", target, .{
                    .make_table_literal = .{
                        .schema = schema,
                        .row_keys = row_keys,
                        .row_count = @intCast(row_count),
                        .origin_module = input.module,
                        .origin_atom = @bitCast(func.origins.items[op_index]),
                        .key_lineage = roles.key_lineage,
                        .owner_lineage = roles.owner_lineage,
                        .cols = cols_range,
                    },
                });
            },
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .eq,
            .lt,
            .le,
            .gt,
            .ge,
            => {
                const ops = op.operands();
                const operand_ty = ssa.regClass(input.types, func.types.items[ops.lhs]);
                try codes.append(input.allocator, bytecode.Code{
                    .tag = bytecodeTagFor(op.tag, operand_ty),
                    .a = target,
                    .b = reg[ops.lhs],
                    .c = reg[ops.rhs],
                });
            },
            .neg,
            .not,
            => {
                const operand_ty = ssa.regClass(input.types, func.types.items[op.operand()]);
                try codes.append(input.allocator, bytecode.Code{
                    .tag = bytecodeTagFor(op.tag, operand_ty),
                    .a = target,
                    .b = reg[op.operand()],
                });
            },
            .date_diff, .date_add, .time_add, .combine_datetime => try codes.append(input.allocator, bytecode.Code{
                .tag = switch (op.tag) {
                    .date_diff => .@"date-diff",
                    .date_add => .@"date-add",
                    .time_add => .@"time-add",
                    .combine_datetime => .@"combine-datetime",
                    else => unreachable,
                },
                .a = target,
                .b = reg[op.operands().lhs],
                .c = reg[op.operands().rhs],
            }),
            .assert => try codes.append(input.allocator, bytecode.Code.abcAux(
                .assert,
                bytecode.Code.assertAux(
                    ssa.regClass(input.types, func.types.items[op.ternary().second]).isObject(),
                    ssa.regClass(input.types, func.types.items[op.ternary().third]).isObject(),
                ),
                reg[op.ternary().first],
                reg[op.ternary().second],
                reg[op.ternary().third],
            )),
            .cast => try codes.append(input.allocator, bytecode.Code{
                .tag = castTagFor(ssa.regClass(input.types, func.types.items[op.operand()]), ssa.regClass(input.types, func.types.items[op_index])),
                .a = target,
                .b = reg[op.operand()],
            }),
            .make_variant => {
                const packed_const = try addConstant(input.allocator, &local_constants, op.literalBits());
                try codes.append(input.allocator, bytecode.Code.abc(
                    .@"make-variant",
                    target,
                    reg[op.operand()],
                    std.math.cast(u16, packed_const) orelse return error.CellTooLarge,
                ));
            },
            .unbox => try codes.append(input.allocator, bytecode.Code{
                .tag = .unbox,
                .a = target,
                .b = reg[op.operand()],
            }),
            .variant => try codes.append(input.allocator, bytecode.Code{
                .tag = .@"variant-tag",
                .a = target,
                .b = reg[op.operand()],
            }),
            .closure => {
                const child_index: usize = op.funcIndex();
                const captures = op.extra(func);
                // A direct self-reference resolves to the running frame's own prototype at
                // runtime, so it bakes no constant and lists no child: avoiding the proto<->
                // closure-constant reference cycle a self-referencing constant would create. A
                // top-level generic def captures nothing, so the self-closure carries no captures.
                if (child_index == func_index) {
                    if (captures.len != 0) return error.CellTooLarge;
                    try codes.append(input.allocator, .{ .tag = .@"self-closure", .a = target });
                } else {
                    const child_proto = protos[child_index] orelse return switch (reasons[child_index] orelse .cell_too_large) {
                        .unsupported_query => error.UnsupportedQuery,
                        .cell_too_large => error.CellTooLarge,
                    };
                    const same_group = scc_ids[child_index] == scc_ids[func_index];
                    if (!same_group) {
                        const seen = for (child_indices.items) |existing| {
                            if (existing == child_index) break true;
                        } else false;
                        if (!seen) {
                            try children.append(input.allocator, child_proto);
                            try child_indices.append(input.allocator, child_index);
                        }
                    }

                    if (captures.len == 0 and !same_group) {
                        const closure_obj = try obj_mod.ClosureObject.init(input.allocator, child_proto, &.{});
                        try ownDurable(input.allocator, &owned_objects, closure_obj);
                        const constant = try addConstant(input.allocator, &local_constants, obj_mod.intFromPtr(closure_obj));
                        try codes.append(input.allocator, bytecode.Code.au32(.@"const", target, constant));
                    } else {
                        const cap_regs = try desc_pool.pushMappedRegs(input.allocator, reg, captures);
                        try desc_pool.emitOp(input.allocator, &codes, .@"make-closure", target, .{
                            .make_closure = .{
                                .proto = child_proto,
                                .captures = cap_regs,
                            },
                        });
                    }
                }
            },
            .perform => {
                const p = op.pair();
                try codes.append(input.allocator, .{
                    .tag = .perform,
                    .a = target,
                    .b = reg[p.first],
                    .c = reg[p.second],
                });
            },
            .@"resume" => {
                const p = op.pair();
                try codes.append(input.allocator, .{
                    .tag = .@"resume",
                    .a = target,
                    .b = reg[p.first],
                    .c = reg[p.second],
                });
            },
            .handle_push => {
                const p = op.pair();
                const code_index: u32 = @intCast(codes.items.len);
                const desc_index = try desc_pool.emitOpIndex(input.allocator, &codes, .@"push-handler", 0, .{
                    .push_handler = .{
                        .handler = reg[p.first],
                        .effect = reg[p.second],
                        .pad_offset = 0,
                        .inlineable = op.literalBits() != 0,
                    },
                });
                try pending_handles.append(input.allocator, .{
                    .push_op = @intCast(op_index),
                    .code_index = code_index,
                    .desc_index = desc_index,
                });
            },
            .handle_pop => {
                const p = op.pair();
                const pop_index: u32 = @intCast(codes.items.len);
                try codes.append(input.allocator, .{
                    .tag = .@"pop-handler",
                    .a = target,
                    .b = reg[p.first],
                });
                var pending_index = pending_handles.items.len;
                var matched = false;
                while (pending_index > 0) {
                    pending_index -= 1;
                    const pending = pending_handles.items[pending_index];
                    if (pending.push_op != p.second) continue;
                    // Landing pad is the instruction immediately after pop-handler, relative to
                    // push-handler's next_ip (`code_index + 1`): `(pop_index + 1) - (code_index + 1)`.
                    const offset = @as(i64, pop_index) - @as(i64, pending.code_index);
                    codes.items[pending.code_index].a = target;
                    desc_pool.descriptors.items[pending.desc_index].push_handler.pad_offset =
                        std.math.cast(i32, offset) orelse return error.CellTooLarge;
                    _ = pending_handles.orderedRemove(pending_index);
                    matched = true;
                    break;
                }
                if (!matched) return error.CellTooLarge;
            },
            .call, .tail_call => {
                if (op.tag == .tail_call and ssa.regClass(input.types, func.types.items[op_index]).isObject()) result_is_object = true;
                const c = op.callArgs(func);
                const args = c.args;
                for (args, 0..) |arg, idx| {
                    try codes.append(input.allocator, .{
                        .tag = .move,
                        .a = @intCast(scratch_base + idx),
                        .b = reg[arg],
                    });
                }
                max_scratch = @max(max_scratch, @as(u32, @intCast(args.len + 1)));
                try codes.append(input.allocator, .{
                    .tag = if (op.tag == .tail_call) .@"tail-call" else .call,
                    .a = reg[c.callee],
                    .b = @intCast(scratch_base),
                });
                if (op.tag == .call) {
                    try codes.append(input.allocator, .{
                        .tag = .move,
                        .a = target,
                        .b = @intCast(scratch_base),
                    });
                }
            },
            // A self-call carries no callee value: the window is laid out as for call, but the
            // op targets the running frame's own prototype (see vm.zig).
            .call_self, .tail_call_self => {
                if (op.tag == .tail_call_self and ssa.regClass(input.types, func.types.items[op_index]).isObject()) result_is_object = true;
                const args = op.extra(func);
                for (args, 0..) |arg, idx| {
                    try codes.append(input.allocator, .{
                        .tag = .move,
                        .a = @intCast(scratch_base + idx),
                        .b = reg[arg],
                    });
                }
                max_scratch = @max(max_scratch, @as(u32, @intCast(args.len + 1)));
                try codes.append(input.allocator, .{
                    .tag = if (op.tag == .tail_call_self) .@"tail-call-self" else .@"call-self",
                    .a = @intCast(scratch_base),
                });
                if (op.tag == .call_self) {
                    try codes.append(input.allocator, .{
                        .tag = .move,
                        .a = target,
                        .b = @intCast(scratch_base),
                    });
                }
            },
            // The native id resolves to its fn pointer in a register one past the argument
            // window, then the general call-native invokes it (the result lands in target).
            .call_native => {
                const args = op.extra(func);
                var arg_regs_buf: [16]bytecode.Register = undefined;
                const arg_regs = if (args.len <= arg_regs_buf.len)
                    arg_regs_buf[0..args.len]
                else
                    try input.allocator.alloc(bytecode.Register, args.len);
                defer if (args.len > arg_regs_buf.len) input.allocator.free(arg_regs);
                for (args, 0..) |arg, idx| arg_regs[idx] = reg[arg];
                try emitNativeCall(input.allocator, &codes, op.nativeId(), target, arg_regs, scratch_base, &max_scratch);
            },
            .col_constant => try codes.append(input.allocator, bytecode.Code.abcAux(
                .@"col-constant",
                bytecode.Code.dtFlagAux(@fromBackingInt(@as(u8, @truncate(op.data))), ((op.data >> 8) & 1) != 0),
                target,
                reg[op.a],
                reg[op.b],
            )),
            .col_apply => {
                const ap = op.apply(func);
                const inputs = try desc_pool.pushMappedRegs(input.allocator, reg, ap.inputs);
                try desc_pool.emitOp(input.allocator, &codes, .@"col-apply", target, .{
                    .col_apply = .{
                        .closure = reg[ap.closure],
                        .inputs = inputs,
                        .mask = if (ap.mask) |m| reg[m] else null,
                        .dt = ap.dt,
                        .nullable = ap.nullable,
                    },
                });
            },
            .branch => {
                const targets = op.branchTargets();
                try jump_patches.append(input.allocator, .{
                    .code_index = @intCast(codes.items.len),
                    .target_op = func.blockStart(targets.else_block),
                });
                try codes.append(input.allocator, bytecode.Code{
                    .tag = .@"jmp-if-zero",
                    .a = reg[op.operand()],
                });
                const then_start = func.blockStart(targets.then_block);
                if (then_start != op_index + 1) {
                    try jump_patches.append(input.allocator, .{
                        .code_index = @intCast(codes.items.len),
                        .target_op = then_start,
                    });
                    try codes.append(input.allocator, bytecode.Code{ .tag = .jmp });
                }
            },
            .jump => {
                const target_start = func.blockStart(op.jumpTarget());
                const args = op.extra(func);
                if (args.len > 0) {
                    const pairs = try input.allocator.alloc(regalloc.CopyPair, args.len);
                    defer input.allocator.free(pairs);
                    for (args, 0..) |arg, idx| {
                        pairs[idx] = .{ .src = reg[arg], .dst = reg[target_start + idx] };
                    }
                    if (try regalloc.emitParallelCopy(input.allocator, &codes, pairs, scratch_base)) {
                        max_scratch = @max(max_scratch, 1);
                    }
                }
                if (target_start != op_index + 1) {
                    try jump_patches.append(input.allocator, .{
                        .code_index = @intCast(codes.items.len),
                        .target_op = target_start,
                    });
                    try codes.append(input.allocator, bytecode.Code{ .tag = .jmp });
                }
            },
            .ret => {
                if (ssa.regClass(input.types, func.types.items[op.operand()]).isObject()) result_is_object = true;
                try codes.append(input.allocator, bytecode.Code{
                    .tag = .ret,
                    .a = reg[op.operand()],
                });
            },
        }
        const origin = func.origins.items[op_index];
        if (codes.items.len > ip) {
            const origin_bits: u64 = if (origin == source_mod.Atom.root) 0 else @bitCast(origin);
            const prev_bits: u64 = if (source_map.items.len > 0) source_map.items[source_map.items.len - 1].origin else 0;
            if (origin_bits != prev_bits) {
                try source_map.append(input.allocator, .{
                    .ip_offset = ip,
                    .origin = origin_bits,
                });
            }
        }
    }
    if (pending_handles.items.len != 0) return error.CellTooLarge;
    if (scratch_base + max_scratch > bytecode.max_registers_limit) return error.CellTooLarge;

    for (jump_patches.items) |patch| {
        const offset = @as(i64, ip_by_op.items[patch.target_op]) - (@as(i64, patch.code_index) + 1);
        codes.items[patch.code_index].setI32(std.math.cast(i32, offset) orelse return error.CellTooLarge);
    }

    const name = switch (func.owner) {
        .lambda => try input.allocator.print("lambda_{d}", .{func_index}),
        .cell => |cell| try input.allocator.print("cell_{d}_{d}_{d}", .{
            cell.module,
            cell.atom.event,
            cell.atom.offset,
        }),
    };
    errdefer input.allocator.free(name);

    std.mem.sort(u16, read_slots.list.items, {}, std.sort.asc(u16));
    std.mem.sort(u16, write_slots.list.items, {}, std.sort.asc(u16));
    std.mem.sort(u16, object_slots.list.items, {}, std.sort.asc(u16));

    const codes_owned = try codes.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(codes_owned);

    const constants_owned = try local_constants.list.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(constants_owned);

    const strings_owned = try input.allocator.alloc([]const u8, string_constants.list.items.len);
    var strings_made: usize = 0;
    errdefer {
        for (strings_owned[0..strings_made]) |s| input.allocator.free(s);
        input.allocator.free(strings_owned);
    }
    for (string_constants.list.items, 0..) |bytes, idx| {
        strings_owned[idx] = try input.allocator.dupe(u8, bytes);
        strings_made = idx + 1;
    }

    const reads_owned = try read_slots.list.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(reads_owned);

    const writes_owned = try write_slots.list.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(writes_owned);

    const objects_owned = try object_slots.list.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(objects_owned);

    if (capture_count > num_params) return error.CellTooLarge;
    var capture_kinds_owned: []const bytecode.SlotKind = &.{};
    if (capture_count > 0) {
        const kinds = try input.allocator.alloc(bytecode.SlotKind, capture_count);
        const cap_base = num_params - capture_count;
        for (0..capture_count) |i| {
            kinds[i] = ssa.slotKind(input.types, func.types.items[cap_base + i]);
        }
        capture_kinds_owned = kinds;
    }
    errdefer if (capture_kinds_owned.len > 0) input.allocator.free(capture_kinds_owned);

    const source_map_owned = try source_map.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(source_map_owned);

    const owned_objects_slice = try owned_objects.toOwnedSlice(input.allocator);
    errdefer {
        for (owned_objects_slice) |bits| {
            obj_mod.release(obj_mod.ptrFromInt(*anyopaque, bits), input.allocator);
        }
        input.allocator.free(owned_objects_slice);
    }

    const descriptors_owned = try desc_pool.descriptors.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(descriptors_owned);

    const desc_regs_owned = try desc_pool.regs.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(desc_regs_owned);

    const desc_table_cols_owned = try desc_pool.table_cols.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(desc_table_cols_owned);

    const desc_u32s_owned = try desc_pool.u32s.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(desc_u32s_owned);

    const children_owned = try children.toOwnedSlice(input.allocator);
    errdefer input.allocator.free(children_owned);

    const proto = if (target_proto) |shell| shell else try input.allocator.create(bytecode.Prototype);
    errdefer if (target_proto == null) input.allocator.destroy(proto);
    const group = if (target_proto) |shell| shell.group else null;

    proto.* = .{
        .name = name,
        .cell_id = switch (func.owner) {
            .cell => |cell| @bitCast(cell),
            .lambda => null,
        },
        .code = codes_owned,
        .constants = constants_owned,
        .source_map = source_map_owned,
        .max_registers = @intCast(scratch_base + max_scratch),
        .num_params = @intCast(num_params),
        .read_slots = reads_owned,
        .write_slots = writes_owned,
        .object_slots = objects_owned,
        .capture_kinds = capture_kinds_owned,
        .result_is_object = result_is_object,
        .string_constants = strings_owned,
        .owned_objects = owned_objects_slice,
        .descriptors = descriptors_owned,
        .desc_regs = desc_regs_owned,
        .desc_table_cols = desc_table_cols_owned,
        .desc_u32s = desc_u32s_owned,
        .children = children_owned,
        .group = group,
    };
    if (std.debug.runtime_safety) bytecode.verifyPrototype(proto) catch unreachable;
    for (children_owned) |child| child.retain(); // this proto now holds a reference to each external child
    return proto;
}

const JumpPatch = struct {
    code_index: u32,
    target_op: u32,
};

/// An emitted push-handler awaiting its pop: the pop's target becomes the entry's dest and
/// the descriptor's offset points at the landing pad just after the pop.
const PendingHandle = struct {
    push_op: u32,
    code_index: u32,
    desc_index: u32,
};

/// Worst-case scratch-window width for a function. Exhaustive over `ssa.OpTag` so any new
/// scratch-using op must declare its width here rather than panicking on `@intCast` to `u16`.
fn extraRegisters(func: *const ssa.Function, types: *const type_table.Table) error{CellTooLarge}!usize {
    var extra_regs: usize = if (func.blockArgCount(0) > 1) 1 else 0;
    for (func.codes.items) |op| {
        const needed: usize = switch (op.tag) {
            .make_vector => 2,
            .get_field, .get_item, .get_row => if (op.access().index > std.math.maxInt(u16)) 1 else 0,
            .call, .tail_call, .call_self, .tail_call_self => @as(usize, op.extraLen()) + 1,
            .call_native => @as(usize, op.extraLen()),
            .make_presentation => 1 + @as(usize, op.c),
            .without_seat => 1,
            .merge_presentation => 2,
            .make_table_cols => blk: {
                if (op.cols(func).values.len == 0) return error.CellTooLarge;
                break :blk 0;
            },
            .make_record,
            .make_variant,
            .vec_seal,
            .closure,
            .table_from_records,
            .flatten,
            .parse_table,
            .col_match,
            .col_segment,
            .col_order,
            .col_apply,
            .col_nest,
            .col_nest_join,
            .reshape_pivot,
            .reshape_unpivot,
            => 0,
            .make_table => blk: {
                const row_ty = types.tableRow(op.typeId()).?;
                const fields = types.get(row_ty).record.fields;
                if (fields.len == 0) return error.CellTooLarge;
                break :blk if (op.makeTableFromColumns() != null) 0 else fields.len + 2;
            },
            .jump => if (op.extraLen() > 1) 1 else 0,
            .arg,
            .get_slot,
            .set_slot,
            .const_val,
            .const_str,
            .const_list,
            .const_table,
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .neg,
            .eq,
            .lt,
            .le,
            .gt,
            .ge,
            .not,
            .select,
            .date_diff,
            .date_add,
            .time_add,
            .combine_datetime,
            .cast,
            .unbox,
            .variant,
            .assert,
            .len,
            .slice_tail,
            .slice,
            .get_at,
            .get_row_at,
            .vec_alloc,
            .vec_set,
            .perform,
            .@"resume",
            .handle_push,
            .handle_pop,
            .branch,
            .ret,
            .exec_plan,
            .reverse,
            .distinct,
            .col_constant,
            .col_compact,
            .col_gather,
            .col_coalesce,
            .col_reduce,
            .col_reduce_seg,
            .col_scan_seg,
            .col_take,
            .table_column_meta,
            .table_apply,
            => 0,
        };
        extra_regs = @max(extra_regs, needed);
    }
    return extra_regs;
}

const SlotSet = struct {
    list: std.ArrayList(u16) = .empty,
    seen: std.AutoHashMapUnmanaged(u16, void) = .empty,

    fn deinit(self: *SlotSet, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.seen.deinit(allocator);
    }

    fn add(self: *SlotSet, allocator: std.mem.Allocator, slot: u16) !void {
        const entry = try self.seen.getOrPut(allocator, slot);
        if (entry.found_existing) return;
        errdefer _ = self.seen.remove(slot);
        try self.list.append(allocator, slot);
    }
};

const ConstantPool = struct {
    list: std.ArrayList(u64) = .empty,
    index: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn deinit(self: *ConstantPool, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.index.deinit(allocator);
    }

    fn add(self: *ConstantPool, allocator: std.mem.Allocator, value: u64) error{ OutOfMemory, CellTooLarge }!u32 {
        if (self.index.get(value)) |existing| return existing;
        const id = std.math.cast(u32, self.list.items.len) orelse return error.CellTooLarge;
        try self.index.put(allocator, value, id);
        errdefer _ = self.index.remove(value);
        try self.list.append(allocator, value);
        return id;
    }
};

const StringPool = struct {
    list: std.ArrayList([]const u8) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    fn deinit(self: *StringPool, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.index.deinit(allocator);
    }

    fn add(self: *StringPool, allocator: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, CellTooLarge }!u32 {
        if (self.index.get(bytes)) |existing| return existing;
        const id = std.math.cast(u32, self.list.items.len) orelse return error.CellTooLarge;
        try self.index.put(allocator, bytes, id);
        errdefer _ = self.index.remove(bytes);
        try self.list.append(allocator, bytes);
        return id;
    }
};

fn addSlot(allocator: std.mem.Allocator, set: *SlotSet, slot: u16) !void {
    return set.add(allocator, slot);
}

fn addConstant(allocator: std.mem.Allocator, pool: *ConstantPool, value: u64) error{ OutOfMemory, CellTooLarge }!u32 {
    return pool.add(allocator, value);
}

/// The runtime DataType of a non-nullable select result for the batch interpreter, or null
/// when nullable or not directly storable in a flat vector.
fn selectDataType(types: *const type_table.Table, ty: type_table.TypeId) ?obj_mod.DataType {
    if (ssa.isNullable(types, ty)) return null;
    return ssa.dataTypeOf(types, ty);
}

fn castTagFor(from: ssa.RegClass, to: ssa.RegClass) bytecode.Code.Tag {
    return switch (from) {
        .int => switch (to) {
            .float => .@"int-to-float",
            .decimal => .@"int-to-decimal",
            else => unreachable,
        },
        .decimal => switch (to) {
            .float => .@"decimal-to-float",
            else => unreachable,
        },
        .float => switch (to) {
            .decimal => .@"float-to-decimal",
            else => unreachable,
        },
        else => unreachable,
    };
}

fn bytecodeTagFor(tag: ssa.OpTag, ty: ssa.RegClass) bytecode.Code.Tag {
    return switch (tag) {
        .add => switch (ty) {
            .int => .@"add-int",
            .float => .@"add-float",
            .decimal => .@"add-decimal",
            else => unreachable,
        },
        .sub => switch (ty) {
            .int => .@"sub-int",
            .float => .@"sub-float",
            .decimal => .@"sub-decimal",
            else => unreachable,
        },
        .mul => switch (ty) {
            .int => .@"mul-int",
            .float => .@"mul-float",
            .decimal => .@"mul-decimal",
            else => unreachable,
        },
        .div => switch (ty) {
            .int => .@"div-int",
            .float => .@"div-float",
            .decimal => .@"div-decimal",
            else => unreachable,
        },
        .mod => .@"mod-int", // integer-only
        // bool and type values compare by bits, so they reuse the int comparison.
        .eq => switch (ty) {
            .float => .@"eq-float",
            .decimal => .@"eq-decimal",
            .option, .object => .@"eq-value",
            else => .@"eq-int",
        },
        .lt => switch (ty) {
            .int => .@"lt-int",
            .float => .@"lt-float",
            .decimal => .@"lt-decimal",
            .object, .option => .@"lt-value",
            else => unreachable,
        },
        .le => switch (ty) {
            .int => .@"le-int",
            .float => .@"le-float",
            .decimal => .@"le-decimal",
            .object, .option => .@"le-value",
            else => unreachable,
        },
        .gt => switch (ty) {
            .int => .@"gt-int",
            .float => .@"gt-float",
            .decimal => .@"gt-decimal",
            .object, .option => .@"gt-value",
            else => unreachable,
        },
        .ge => switch (ty) {
            .int => .@"ge-int",
            .float => .@"ge-float",
            .decimal => .@"ge-decimal",
            .object, .option => .@"ge-value",
            else => unreachable,
        },
        .neg => switch (ty) {
            .int => .@"neg-int",
            .float => .@"neg-float",
            .decimal => .@"neg-decimal",
            else => unreachable,
        },
        .not => .not,
        .const_val, .const_str, .make_vector, .make_record, .make_table => unreachable,
        .const_list, .const_table => unreachable,
        .get_field, .get_item, .get_row, .get_at, .get_row_at, .len, .slice_tail, .slice, .reverse, .distinct, .vec_alloc, .vec_set, .vec_seal => unreachable,
        .closure, .call, .call_native, .tail_call, .call_self, .tail_call_self, .branch, .jump => unreachable,
        .perform, .@"resume", .handle_push, .handle_pop => unreachable,
        .ret, .arg, .get_slot, .set_slot, .cast, .unbox, .assert => unreachable,
        .make_variant, .variant => unreachable,
        .select => unreachable,
        .date_diff, .date_add, .time_add, .combine_datetime => unreachable,
        .exec_plan => unreachable,
        .col_constant, .col_compact, .col_order, .col_gather, .col_take, .col_match, .col_coalesce, .col_reduce, .col_segment, .col_reduce_seg, .col_scan_seg, .col_nest, .col_nest_join, .col_apply, .make_presentation, .merge_presentation, .without_seat, .flatten, .table_column_meta, .table_apply, .table_from_records, .reshape_pivot, .reshape_unpivot, .make_table_cols, .parse_table => unreachable,
    };
}
