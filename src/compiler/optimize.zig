//! General SSA cleanup pass (same-block CSE and dead-code elimination), iterated to a fixpoint
//! per function while preserving block structure and terminators.

const std = @import("std");
const ssa = @import("../ir/ssa.zig");
const type_table = @import("../runtime/type_table.zig");

pub fn run(program: *ssa.Program) !void {
    var fi: u32 = 0;
    while (fi < program.functions.items.len) : (fi += 1) {
        try optimizeFunction(program, fi);
    }
    _ = try program.pruneUnreachable(null);
}

fn optimizeFunction(program: *ssa.Program, fi: u32) !void {
    var guard: u32 = 0;
    while (guard < 8) : (guard += 1) {
        const folded = try forwardAndCse(program, fi);
        const pruned = try deadCodeElim(program, fi);
        if (!folded and !pruned) break;
    }
}

const CseContext = struct {
    func: *const ssa.Function,
    codes: []const ssa.Op,
    types: []const type_table.TypeId,
    canon: []const ssa.ValueId,
    epochs: []const u32,

    pub fn hash(self: CseContext, id: ssa.ValueId) u64 {
        const op = self.codes[id];
        const trait = ssa.info(op.tag);
        var h = std.hash.Wyhash.init(0);
        h.update(&.{@backingInt(op.tag)});
        h.update(std.mem.asBytes(&self.types[id]));
        h.update(std.mem.asBytes(&op.data));
        if (trait.reads_mutable_heap) h.update(std.mem.asBytes(&self.epochs[id]));
        if (trait.direct >= 1) hashOperand(&h, self.canon, op.a);
        if (trait.direct >= 2) hashOperand(&h, self.canon, op.b);
        if (trait.direct >= 3) hashOperand(&h, self.canon, op.c);
        switch (trait.extra) {
            .none => {},
            .values => {
                const extra = self.func.extras(op.b, op.c);
                const len: u32 = @intCast(extra.len);
                h.update(std.mem.asBytes(&len));
                for (extra) |v| hashOperand(&h, self.canon, v);
            },
            .data_only => {
                const extra = self.func.extras(op.b, op.c);
                h.update(std.mem.sliceAsBytes(extra));
            },
            else => {
                // Non-value/mixed extra payloads are not currently marked cseable; hash both
                // raw length and canonicalized value operands defensively.
                const vals = self.func.extraValues(op);
                const len: u32 = @intCast(vals.len);
                h.update(std.mem.asBytes(&len));
                for (vals) |v| hashOperand(&h, self.canon, v);
            },
        }
        return h.final();
    }

    pub fn eql(self: CseContext, a: ssa.ValueId, b: ssa.ValueId) bool {
        if (self.types[a] != self.types[b]) return false;
        const x = self.codes[a];
        const y = self.codes[b];
        if (x.tag != y.tag or x.data != y.data) return false;
        if (ssa.info(x.tag).reads_mutable_heap and self.epochs[a] != self.epochs[b]) return false;
        return equivalentOperands(self.func, self.canon, x, y);
    }
};

fn hashOperand(h: *std.hash.Wyhash, canon: []const ssa.ValueId, value: ssa.ValueId) void {
    const mapped = if (value == ssa.no_value) ssa.no_value else canon[value];
    h.update(std.mem.asBytes(&mapped));
}

/// Same-block CSE and dead-wrapper forwarding: forward post-lowering presentation wrappers
/// (identity moves in `emit`) and collapse equivalent pure ops in each block, then rebuild.
fn forwardAndCse(program: *ssa.Program, fi: u32) !bool {
    const a = program.allocator;
    const f = &program.functions.items[fi];
    const old = f.codes.items;

    const canon = try a.alloc(ssa.ValueId, old.len);
    defer a.free(canon);
    const epochs = try a.alloc(u32, old.len);
    defer a.free(epochs);

    const ctx: CseContext = .{
        .func = f,
        .codes = old,
        .types = f.types.items,
        .canon = canon,
        .epochs = epochs,
    };
    var seen: std.HashMapUnmanaged(ssa.ValueId, void, CseContext, 80) = .empty;
    defer seen.deinit(a);

    var block_index: usize = 0;
    var mem_epoch: u32 = 0;
    for (old, 0..) |op, i| {
        const id: ssa.ValueId = @intCast(i);
        while (block_index < f.block_starts.items.len and f.block_starts.items[block_index] == i) {
            seen.clearRetainingCapacity();
            mem_epoch = 0;
            block_index += 1;
        }
        canon[i] = id;
        epochs[i] = mem_epoch;

        const trait = ssa.info(op.tag);
        if (trait.mutates_heap) mem_epoch += 1;
        // Values defined inside a `handle_push .. handle_pop` region do not dominate code
        // after `handle_pop` on the abort edge, so CSE must not reuse them past the landing pad.
        if (op.tag == .handle_pop) seen.clearRetainingCapacity();

        if (trait.cseable) {
            const gop = try seen.getOrPutContext(a, id, ctx);
            if (gop.found_existing) {
                canon[i] = gop.key_ptr.*;
            }
        }
    }

    const keep = try a.alloc(bool, old.len);
    defer a.free(keep);
    for (0..old.len) |i| keep[i] = canon[i] == @as(ssa.ValueId, @intCast(i));
    return rebuild(program, fi, keep, canon);
}

/// Compares raw direct and extra operand slots under `canon`, preserving `no_value` positions.
/// Only called for `cseable` ops, whose entire semantics live in `(operands, data, extra)`.
fn equivalentOperands(func: *const ssa.Function, canon: []const ssa.ValueId, x: ssa.Op, y: ssa.Op) bool {
    const trait = ssa.info(x.tag);
    if (trait.direct >= 1 and !sameOperand(canon, x.a, y.a)) return false;
    if (trait.direct >= 2 and !sameOperand(canon, x.b, y.b)) return false;
    if (trait.direct >= 3 and !sameOperand(canon, x.c, y.c)) return false;
    switch (trait.extra) {
        .none => {},
        .values => {
            if (x.c != y.c) return false;
            const xe = func.extras(x.b, x.c);
            const ye = func.extras(y.b, y.c);
            for (xe, ye) |xv, yv| {
                if (!sameOperand(canon, xv, yv)) return false;
            }
        },
        .data_only => {
            if (x.c != y.c) return false;
            if (!std.mem.eql(u32, func.extras(x.b, x.c), func.extras(y.b, y.c))) return false;
        },
        else => {
            const xe = func.extraValues(x);
            const ye = func.extraValues(y);
            if (xe.len != ye.len) return false;
            for (xe, ye) |xv, yv| {
                if (!sameOperand(canon, xv, yv)) return false;
            }
        },
    }
    return true;
}

fn sameOperand(canon: []const ssa.ValueId, a: ssa.ValueId, b: ssa.ValueId) bool {
    if (a == ssa.no_value or b == ssa.no_value) return a == b;
    return canon[a] == canon[b];
}

/// Marks every op reachable from a root (a terminator, a side effect, a trapping/effectful op,
/// or a block arg), then rebuilds keeping only the live ones.
fn deadCodeElim(program: *ssa.Program, fi: u32) !bool {
    const a = program.allocator;
    const f = &program.functions.items[fi];
    const old = f.codes.items;
    const old_types = f.types.items;

    const live = try a.alloc(bool, old.len);
    defer a.free(live);
    @memset(live, false);

    var work: std.ArrayList(ssa.ValueId) = .empty;
    defer work.deinit(a);
    for (old, 0..) |op, i| {
        if (op.isDceRoot(old_types[i])) {
            live[i] = true;
            try work.append(a, @intCast(i));
        }
    }
    while (work.pop()) |id| {
        var iter = f.iterateValuesConst(old[id]);
        while (iter.next()) |r| {
            if (!live[r]) {
                live[r] = true;
                try work.append(a, r);
            }
        }
    }

    const identity = try a.alloc(ssa.ValueId, old.len);
    defer a.free(identity);
    for (0..old.len) |i| identity[i] = @intCast(i);
    return rebuild(program, fi, live, identity);
}

/// Rebuilds a function into a fresh `ssa.Function` keeping the ops `keep` flags, rewriting every
/// operand through `resolve` (old id -> canonical old id) then the survivor renumbering.
fn rebuild(program: *ssa.Program, fi: u32, keep: []const bool, resolve: []const ssa.ValueId) !bool {
    var rw = try ssa.Rewriter.init(program, fi);
    defer rw.deinit();

    var dropped = false;
    for (0..rw.src().codes.items.len) |i| {
        _ = try rw.advanceBlocks(i);
        if (!keep[i]) {
            dropped = true;
            continue;
        }
        _ = try rw.copyOpResolved(i, resolve);
    }
    try rw.finishBlocks();

    rw.commit();
    return dropped;
}
