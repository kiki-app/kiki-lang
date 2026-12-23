//! Static call inlining over SSA, run before relational lowering.
//! Replaces calls to statically-known local, slot-linked, or caller-captured closures with
//! their spliced bodies so row closures become call-free and eligible for batch execution.
//! Recursive and dynamic callees are skipped; iteration is bounded by `max_iterations`.

const std = @import("std");
const ssa = @import("../ir/ssa.zig");
const type_table = @import("../runtime/type_table.zig");
const Atom = @import("../base/source.zig").Atom;

const max_iterations = 16;

/// Callees larger than this only inline when single-use, bounding multi-use code duplication.
const inline_size_threshold = 48;

/// Hard ceiling on a single caller's op count after inlining, bounding worst-case DAG growth
/// even when the multi-use cost gate is bypassed (single-use or vectorizable contexts).
const max_inline_fn_ops = 4096;

pub fn run(program: *ssa.Program) !void {
    const a = program.allocator;
    var ctx = try Context.init(program);
    defer ctx.deinit();

    var vectorizable = try program.collectRowClosures(a);
    defer vectorizable.deinit();

    var use_counts = try buildUseCounts(program, &ctx);
    defer a.free(use_counts);

    var recursive = try buildRecursive(program, &ctx);
    defer a.free(recursive);

    var iter: usize = 0;
    while (iter < max_iterations) : (iter += 1) {
        var changed = false;
        var fi: u32 = 0;
        while (fi < program.functions.items.len) : (fi += 1) {
            if (try inlineFunction(program, fi, &ctx, use_counts, &vectorizable, recursive)) changed = true;
        }
        if (!changed) break;
        // Refresh all inter-procedural analyses for the next round: a curried def's slot only
        // becomes a closure after its builder call is inlined, rebuilt functions renumber ops,
        // and newly exposed calls can reveal mutual recursion or raise use counts.
        var next_ctx = try Context.init(program);
        errdefer next_ctx.deinit();
        const next_use_counts = try buildUseCounts(program, &next_ctx);
        errdefer a.free(next_use_counts);
        const next_recursive = try buildRecursive(program, &next_ctx);

        ctx.deinit();
        ctx = next_ctx;
        a.free(use_counts);
        use_counts = next_use_counts;
        a.free(recursive);
        recursive = next_recursive;
    }
}

/// The functions that can call themselves back through resolvable callees (`fact` through its own
/// slot, or two helpers through each other). Inlining one would unroll the recursion to the
/// fixpoint bound instead of ending it, so such a function is always called.
fn buildRecursive(program: *const ssa.Program, ctx: *const Context) ![]bool {
    const count = program.functions.items.len;
    const recursive = try program.allocator.alloc(bool, count);
    errdefer program.allocator.free(recursive);
    @memset(recursive, false);
    const visited = try program.allocator.alloc(bool, count);
    defer program.allocator.free(visited);
    for (0..count) |fi| {
        @memset(visited, false);
        recursive[fi] = reaches(program, ctx, @intCast(fi), @intCast(fi), visited);
    }
    return recursive;
}

fn reaches(program: *const ssa.Program, ctx: *const Context, from: u32, target: u32, visited: []bool) bool {
    const func = &program.functions.items[from];
    for (func.codes.items) |op| {
        if (op.tag != .call and op.tag != .tail_call) continue;
        const r = resolveCallee(ctx, from, func, op.a) orelse continue;
        const child = r.funcIndex();
        if (child == target) return true;
        if (visited[child]) continue;
        visited[child] = true;
        if (reaches(program, ctx, child, target, visited)) return true;
    }
    return false;
}

/// How many call sites across reachable functions resolve to each child function: the duplication
/// factor for the cost gate.
fn buildUseCounts(program: *const ssa.Program, ctx: *const Context) ![]u32 {
    const counts = try program.allocator.alloc(u32, program.functions.items.len);
    @memset(counts, 0);
    for (program.functions.items, 0..) |*func, fi| {
        if (!ctx.reachable[fi]) continue;
        for (func.codes.items) |op| {
            if (op.tag != .call and op.tag != .tail_call) continue;
            if (resolveCallee(ctx, @intCast(fi), func, op.a)) |r| counts[r.funcIndex()] += 1;
        }
    }
    return counts;
}

/// Snapshot of a replicable capture from a foreign function (const_val, const_str, or get_slot).
/// Stored by value in `Context` so rebuilding the defining function mid-iteration cannot invalidate
/// ValueId indices into it.
const ReplicatedCapture = struct {
    tag: ssa.OpTag,
    data: u64,
    ty: type_table.TypeId,
    origin: Atom,
};

/// A foreign (slot-linked or creator-captured) closure ready to splice without inspecting its
/// defining function. `captures` is owned by `SlotMap` (or empty for 0-capture local closures).
const ForeignClosure = struct {
    child: u32,
    captures: []const ReplicatedCapture,
};

/// A resolved callee: either a local `.closure` op in the current caller (whose captures live in
/// the caller's value space and are remapped directly), or a snapshotted foreign closure.
const Resolved = union(enum) {
    local: ssa.Op,
    foreign: ForeignClosure,

    fn funcIndex(self: Resolved) u32 {
        return switch (self) {
            .local => |op| op.funcIndex(),
            .foreign => |f| f.child,
        };
    }
};

const SlotMap = std.AutoHashMap(u16, ForeignClosure);

/// How a function's closure is built, when one reachable site builds it: each capture slot maps
/// to the foreign closure it receives (a slot-linked helper, or a 0-capture local closure) or null.
const Creator = struct { captures: []const ?ForeignClosure };
const CreatorMap = std.AutoHashMap(u32, Creator);

/// What callee resolution reads: reachability from cells, the slot map, and the creator map.
const Context = struct {
    program: *const ssa.Program,
    reachable: []bool,
    slots: SlotMap,
    creators: CreatorMap,

    fn init(program: *const ssa.Program) !Context {
        const a = program.allocator;
        const reachable = try program.reachableFunctions(a);
        errdefer a.free(reachable);
        var slots = try buildSlotMap(program, reachable);
        errdefer freeSlotMap(a, &slots);
        const creators = try buildCreatorMap(program, reachable, &slots);
        return .{ .program = program, .reachable = reachable, .slots = slots, .creators = creators };
    }

    fn deinit(self: *Context) void {
        const a = self.program.allocator;
        var it = self.creators.valueIterator();
        while (it.next()) |creator| a.free(creator.captures);
        self.creators.deinit();
        freeSlotMap(a, &self.slots);
        a.free(self.reachable);
    }
};

fn freeSlotMap(a: std.mem.Allocator, slots: *SlotMap) void {
    var it = slots.valueIterator();
    while (it.next()) |entry| a.free(entry.captures);
    slots.deinit();
}

fn recordCreator(
    a: std.mem.Allocator,
    map: *CreatorMap,
    ambiguous: *std.AutoHashMap(u32, void),
    func: *const ssa.Function,
    slots: *const SlotMap,
    child: u32,
    capture_ids: []const ssa.ValueId,
) !void {
    if (ambiguous.contains(child)) return;
    if (map.fetchRemove(child)) |stale| {
        a.free(stale.value.captures);
        try ambiguous.put(child, {});
        return;
    }
    const codes = func.codes.items;
    const captures = try a.alloc(?ForeignClosure, capture_ids.len);
    errdefer a.free(captures);
    for (capture_ids, 0..) |capture, k| {
        const value = codes[capture];
        captures[k] = switch (value.tag) {
            .get_slot => slots.get(value.slot()),
            .closure => if (value.extra(func).len == 0)
                ForeignClosure{ .child = value.funcIndex(), .captures = &.{} }
            else
                null,
            else => null,
        };
    }
    try map.put(child, .{ .captures = captures });
}

/// Maps a function to what its one reachable creation site captures. Captures are snapshotted
/// here so a later rebuild of the creating function cannot leave stale value ids behind.
fn buildCreatorMap(program: *const ssa.Program, reachable: []const bool, slots: *const SlotMap) !CreatorMap {
    const a = program.allocator;
    var map: CreatorMap = .init(a);
    errdefer {
        var it = map.valueIterator();
        while (it.next()) |creator| a.free(creator.captures);
        map.deinit();
    }
    var ambiguous: std.AutoHashMap(u32, void) = .init(a);
    defer ambiguous.deinit();
    var cap_scratch: std.ArrayList(ssa.ValueId) = .empty;
    defer cap_scratch.deinit(a);
    for (program.functions.items, 0..) |*func, fi| {
        if (!reachable[fi]) continue;
        for (func.codes.items) |op| {
            switch (op.tag) {
                .closure => try recordCreator(a, &map, &ambiguous, func, slots, op.funcIndex(), op.extra(func)),
                .exec_plan => {
                    const pid = op.planId();
                    if (pid >= program.plans.items.len) continue;
                    const p = &program.plans.items[pid];
                    const inputs = op.extra(func);
                    const Ctx = struct {
                        a: std.mem.Allocator,
                        map: *CreatorMap,
                        ambiguous: *std.AutoHashMap(u32, void),
                        func: *const ssa.Function,
                        slots: *const SlotMap,
                        p: *const ssa.plan.Plan,
                        inputs: []const ssa.ValueId,
                        scratch: *std.ArrayList(ssa.ValueId),
                    };
                    try p.forEachRowExpr(
                        Ctx{
                            .a = a,
                            .map = &map,
                            .ambiguous = &ambiguous,
                            .func = func,
                            .slots = slots,
                            .p = p,
                            .inputs = inputs,
                            .scratch = &cap_scratch,
                        },
                        struct {
                            fn visit(c: Ctx, expr: ssa.plan.RowExpr) std.mem.Allocator.Error!void {
                                const cap_slots = expr.captures.slice(c.p.captures.items);
                                c.scratch.clearRetainingCapacity();
                                try c.scratch.ensureUnusedCapacity(c.a, cap_slots.len);
                                for (cap_slots) |slot| c.scratch.appendAssumeCapacity(c.inputs[slot]);
                                try recordCreator(c.a, c.map, c.ambiguous, c.func, c.slots, expr.func_index, c.scratch.items);
                            }
                        }.visit,
                    );
                },
                else => {},
            }
        }
    }
    return map;
}

/// Whether `func` is a pure, total slot producer whose body has no observable side effects,
/// assertions, or traps that skipping `get_slot` (via inlining + DCE) would silently bypass.
fn isPureTotalSlotProducer(func: *const ssa.Function) bool {
    if (func.block_starts.items.len != 1) return false;
    for (func.codes.items, 0..) |op, i| {
        switch (op.tag) {
            .set_slot, .ret, .closure => {},
            else => if (!op.isSpeculatable(func.types.items[i], true)) return false,
        }
    }
    return true;
}

/// Maps a global slot to the closure a single pure/total cell assigns to it (`set_slot N <closure>`),
/// snapshotting its replicable captures (constants and `get_slot`s) by value. Slots with multiple
/// writers, impure/fallible producers, or non-replicable captures are excluded.
fn buildSlotMap(program: *const ssa.Program, reachable: []const bool) !SlotMap {
    const a = program.allocator;
    var map: SlotMap = .init(a);
    errdefer freeSlotMap(a, &map);
    var ambiguous: std.AutoHashMap(u16, void) = .init(a);
    defer ambiguous.deinit();

    for (program.functions.items, 0..) |*func, fi| {
        if (!reachable[fi]) continue;
        const codes = func.codes.items;
        const types = func.types.items;
        const origins = func.origins.items;
        const pure_producer = isPureTotalSlotProducer(func);
        for (codes) |op| {
            if (op.tag != .set_slot) continue;
            const slot = op.slot();
            if (ambiguous.contains(slot)) continue;
            if (map.fetchRemove(slot)) |stale| {
                a.free(stale.value.captures);
                try ambiguous.put(slot, {});
                continue;
            }
            if (!pure_producer) {
                try ambiguous.put(slot, {});
                continue;
            }
            const value = codes[op.operand()];
            if (value.tag != .closure) {
                try ambiguous.put(slot, {});
                continue;
            }
            const capture_ids = value.extra(func);
            var replicable = true;
            for (capture_ids) |capture| {
                switch (codes[capture].tag) {
                    .const_val, .const_str, .get_slot => {},
                    else => {
                        replicable = false;
                        break;
                    },
                }
            }
            if (!replicable) continue;
            const snap = try a.alloc(ReplicatedCapture, capture_ids.len);
            errdefer a.free(snap);
            for (capture_ids, 0..) |capture, k| {
                snap[k] = .{
                    .tag = codes[capture].tag,
                    .data = codes[capture].literalBits(),
                    .ty = types[capture],
                    .origin = origins[capture],
                };
            }
            try map.put(slot, .{ .child = value.funcIndex(), .captures = snap });
        }
    }
    return map;
}

/// Resolves a call's callee to the closure to inline: a local closure op (captures are caller
/// values), a get_slot of a linked helper (looked up in slots), or a capture argument of the
/// caller that its one creation site fills with either. Null for anything else.
fn resolveCallee(ctx: *const Context, fi: u32, func: *const ssa.Function, callee: ssa.ValueId) ?Resolved {
    const c = func.codes.items[callee];
    return switch (c.tag) {
        .closure => .{ .local = c },
        .get_slot => if (ctx.slots.get(c.slot())) |entry| .{ .foreign = entry } else null,
        .arg => blk: {
            const creator = ctx.creators.get(fi) orelse break :blk null;
            const num_args = func.blockArgCount(0);
            // The arguments are the parameters, then the captures in the closure's order; a
            // parameter is a computed callee, and a join argument is not an argument at all.
            if (callee >= num_args or creator.captures.len > num_args) break :blk null;
            const num_params = num_args - creator.captures.len;
            if (callee < num_params) break :blk null;
            const entry = creator.captures[callee - num_params] orelse break :blk null;
            break :blk .{ .foreign = entry };
        },
        else => null,
    };
}

/// Rebuilds function fi, splicing every inlinable call. Returns whether anything was inlined.
fn inlineFunction(
    program: *ssa.Program,
    fi: u32,
    ctx: *const Context,
    use_counts: []const u32,
    vectorizable: *const std.AutoHashMap(u32, void),
    recursive: []const bool,
) !bool {
    const func = &program.functions.items[fi];
    const old = func.codes.items;
    const old_types = func.types.items;
    const old_starts = func.block_starts.items;

    const uses = try refCounts(program, fi);
    defer program.allocator.free(uses);

    const resolved = try program.allocator.alloc(?Resolved, old.len);
    defer program.allocator.free(resolved);
    const drop = try program.allocator.alloc(bool, old.len);
    defer program.allocator.free(drop);
    @memset(resolved, null);
    @memset(drop, false);

    var projected_size = old.len;
    var any = false;
    for (old, 0..) |op, i| {
        if (op.tag != .call and op.tag != .tail_call) continue;
        const r = resolveCallee(ctx, fi, func, op.a) orelse continue;
        const child = r.funcIndex();
        if (!shouldInline(program, child, fi, projected_size, use_counts, vectorizable, recursive)) continue;
        if (old[op.a].tag == .closure) {
            if (uses[op.a] != 1) continue; // a local closure must be single-use so we can drop it
            drop[op.a] = true;
        }
        resolved[i] = r;
        projected_size += program.functions.items[child].codes.items.len;
        any = true;
    }
    if (!any) return false;

    var rw = try ssa.Rewriter.init(program, fi);
    defer rw.deinit();
    var caller_terminators: std.ArrayList(ssa.ValueId) = .empty;
    defer caller_terminators.deinit(program.allocator);
    // Where each caller block starts in the new numbering.
    const block_map = try program.allocator.alloc(ssa.BlockId, old_starts.len);
    defer program.allocator.free(block_map);

    for (old, 0..) |op, i| {
        try rw.advanceBlocksMapped(i, block_map);
        if (drop[i]) {
            rw.remap[i] = 0;
        } else if (resolved[i]) |r| {
            rw.out.effects = rw.out.effects.merge(program.functions.items[r.funcIndex()].effects);
            rw.remap[i] = try splice(program, op, r, fi, rw.remap, old_types[i], &rw);
        } else {
            const id = try rw.copyOp(i);
            if (op.tag == .branch or op.tag == .jump) try caller_terminators.append(program.allocator, id);
        }
    }
    try rw.finishBlocksMapped(block_map);
    rw.remapTerminators(caller_terminators.items, block_map);
    rw.commit();
    return true;
}

/// Splices child function `r.funcIndex()` for the call op, returning the call's result
/// value (already in caller numbering). For a tail_call the child's rets stay rets.
fn splice(
    program: *ssa.Program,
    op: ssa.Op,
    r: Resolved,
    fi: u32,
    remap: []const ssa.ValueId,
    result_ty: type_table.TypeId,
    rw: *ssa.Rewriter,
) !ssa.ValueId {
    const a = program.allocator;
    const caller_fn = &program.functions.items[fi];
    const child = r.funcIndex();
    const child_fn = &program.functions.items[child];
    const cf = child_fn.codes.items;
    const cft = child_fn.types.items;
    const cfo = child_fn.origins.items;
    const cstarts = child_fn.block_starts.items;

    const args = op.callArgs(caller_fn).args;

    const capture_vals = switch (r) {
        .local => |closure_op| blk: {
            const captures = closure_op.extra(caller_fn);
            const vals = try a.alloc(ssa.ValueId, captures.len);
            for (captures, 0..) |capture, k| vals[k] = remap[capture];
            break :blk vals;
        },
        .foreign => |foreign| blk: {
            const vals = try a.alloc(ssa.ValueId, foreign.captures.len);
            errdefer a.free(vals);
            for (foreign.captures, 0..) |cap, k| {
                vals[k] = try rw.addOp(.{ .tag = cap.tag, .data = cap.data }, cap.origin, cap.ty);
            }
            break :blk vals;
        },
    };
    defer a.free(capture_vals);

    const num_args: usize = child_fn.blockArgCount(0);
    std.debug.assert(capture_vals.len <= num_args);
    const num_params = num_args - capture_vals.len;
    std.debug.assert(args.len == num_params);

    const cmap = try a.alloc(ssa.ValueId, cf.len);
    defer a.free(cmap);

    // The child's blocks after its first land at base, base + 1, ...; the caller continues in the
    // child's last block when the child's one ret ends it, else in a continuation block after.
    const base: u32 = @intCast(rw.out.block_starts.items.len);
    var rets: usize = 0;
    for (cf) |cop| rets += @intFromBool(cop.tag == .ret);
    const merge_tail = rets == 1 and cf[cf.len - 1].tag == .ret;
    const continuation: ?u32 = if (op.tag == .tail_call or merge_tail) null else base + @as(u32, @intCast(cstarts.len)) - 1;

    var result: ssa.ValueId = 0;
    var next_cstart: usize = 1;
    for (cf, 0..) |cop, ci| {
        while (next_cstart < cstarts.len and cstarts[next_cstart] == ci) : (next_cstart += 1) {
            _ = try rw.startBlock();
        }
        switch (cop.tag) {
            .arg => if (ci < num_args) {
                cmap[ci] = if (ci < num_params) remap[args[ci]] else capture_vals[ci - num_params];
            } else {
                // A join argument of a later child block stays an argument.
                cmap[ci] = try rw.addOp(cop, cfo[ci], cft[ci]);
            },
            .ret => {
                if (op.tag == .tail_call) {
                    result = try rw.addOp(.{ .tag = .ret, .a = cmap[cop.operand()] }, cfo[ci], .void);
                } else if (merge_tail) {
                    result = cmap[cop.operand()];
                } else {
                    const carried = try rw.addExtra(&.{cmap[cop.operand()]});
                    _ = try rw.addOp(.{ .tag = .jump, .b = carried, .c = 1, .data = continuation.? }, cfo[ci], .void);
                }
            },
            .branch => {
                var clone = cop;
                clone.a = cmap[clone.a];
                clone.b = base + clone.b - 1;
                clone.c = base + clone.c - 1;
                cmap[ci] = try rw.addOp(clone, cfo[ci], cft[ci]);
            },
            .jump => {
                var clone = try rw.out.copyOp(a, child_fn, cop);
                var iter = rw.out.iterateValues(&clone);
                while (iter.next()) |ptr| ptr.* = cmap[ptr.*];
                clone.data = base + clone.jumpTarget() - 1;
                cmap[ci] = try rw.addOp(clone, cfo[ci], cft[ci]);
            },
            else => cmap[ci] = try rw.out.appendRemapped(a, child_fn, cop, cfo[ci], cft[ci], cmap),
        }
    }
    while (next_cstart < cstarts.len) : (next_cstart += 1) {
        _ = try rw.startBlock();
    }
    if (continuation) |block| {
        const started = try rw.startBlock();
        std.debug.assert(started == block);
        const fallback_origin = if (caller_fn.origins.items.len > 0)
            caller_fn.origins.items[0]
        else
            Atom.root;
        result = try rw.addOp(.{ .tag = .arg }, fallback_origin, result_ty);
    }
    return result;
}

/// The single inline decision (fi is the caller). Checks purity, structural spliceability
/// (driven by `ssa.op_info`), recursion, growth cap, and the multi-use cost gate.
fn shouldInline(
    program: *const ssa.Program,
    child: u32,
    fi: u32,
    projected_size: usize,
    use_counts: []const u32,
    vectorizable: *const std.AutoHashMap(u32, void),
    recursive: []const bool,
) bool {
    if (child == fi or recursive[child]) return false;
    const f = program.functions.items[child];
    if (!f.effects.isInlineable()) return false;
    const codes = f.codes.items;
    if (codes.len == 0 or codes[codes.len - 1].tag != .ret) return false;
    if (projected_size + codes.len > max_inline_fn_ops) return false;
    const into_vectorizable = vectorizable.contains(fi);
    for (codes) |op| {
        if (!ssa.info(op.tag).inlineable) return false;
        switch (op.tag) {
            // A raising native carries an effect the caller's effect context must preserve.
            .call_native => if (op.a != 0) return false,
            // A closure-building body can share its child prototype in scalar code, but cannot batch.
            .closure => if (into_vectorizable) return false,
            // `splice` merges child block 0 into the caller's active block, so nothing in the child
            // may branch or jump back to block 0.
            .branch => {
                const t = op.branchTargets();
                if (t.then_block == 0 or t.else_block == 0) return false;
            },
            .jump => if (op.jumpTarget() == 0) return false,
            else => {},
        }
    }
    if (into_vectorizable) return true; // mandatory-for-vectorization: skip the cost budget
    if (use_counts[child] > 1 and codes.len > inline_size_threshold) return false;
    return true;
}

/// How many times each value in function fi is referenced as an operand.
fn refCounts(program: *const ssa.Program, fi: u32) ![]u32 {
    const func = &program.functions.items[fi];
    const codes = func.codes.items;
    const counts = try program.allocator.alloc(u32, codes.len);
    @memset(counts, 0);
    for (codes) |op| {
        var iter = func.iterateValuesConst(op);
        while (iter.next()) |r| counts[r] += 1;
    }
    return counts;
}
