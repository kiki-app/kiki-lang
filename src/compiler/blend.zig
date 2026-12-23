//! If-conversion pass: bottom-up innermost-diamond reducer that collapses speculation-safe
//! control-flow diamonds (including nested `if`s in either arm and `if / else if / else` chains)
//! into straight-line `select` operations so functions can batch through `evalBatch`.

const std = @import("std");
const ssa = @import("../ir/ssa.zig");
const ssa_cfg = @import("../ir/ssa_cfg.zig");

pub fn run(program: *ssa.Program) !void {
    var fi: u32 = 0;
    while (fi < program.functions.items.len) : (fi += 1) {
        try blendFunction(program, fi);
    }
}

const Diamond = struct {
    head: ssa.BlockId,
    then_block: ssa.BlockId,
    else_block: ssa.BlockId,
    join: ssa.BlockId,
    cond: ssa.ValueId,
    merge_join: bool,
};

/// Repeatedly collapses innermost speculation-safe diamonds (`head -> (then, else) -> join`)
/// until a fixpoint. Each reduction removes `then`, `else`, and (when they are `join`'s only
/// predecessors) merges `join` into `head`, exposing any enclosing diamond for the next iteration.
fn blendFunction(program: *ssa.Program, fi: u32) !void {
    const a = program.allocator;
    while (true) {
        const f = &program.functions.items[fi];
        if (f.block_starts.items.len < 4) return;
        const allow_slot_read = f.owner == .cell;

        var cfg = try ssa_cfg.Cfg.compute(f, a);
        defer cfg.deinit(a);

        const d = findDiamond(f, &cfg, allow_slot_read) orelse return;
        try foldDiamond(program, fi, cfg.rpo, d);
    }
}

/// Finds an innermost speculation-safe diamond in reverse RPO order (inner blocks first).
fn findDiamond(
    f: *const ssa.Function,
    cfg: *const ssa_cfg.Cfg,
    allow_slot_read: bool,
) ?Diamond {
    const codes = f.codes.items;
    const block_count: u32 = @intCast(f.block_starts.items.len);
    var idx = cfg.rpo.len;
    while (idx > 0) {
        idx -= 1;
        const h = cfg.rpo[idx];
        const h_end = f.blockEnd(h);
        if (h_end <= f.blockStart(h)) continue;
        const branch = codes[h_end - 1];
        if (branch.tag != .branch) continue;
        const t = branch.branchTargets();
        if (t.then_block == t.else_block) continue;
        if (t.then_block == 0 or t.else_block == 0 or t.then_block == h or t.else_block == h) continue;
        if (t.then_block >= block_count or t.else_block >= block_count) continue;
        if (cfg.predCount(t.then_block) != 1 or cfg.predCount(t.else_block) != 1) continue;

        const then_jump = blockJump(f, t.then_block) orelse continue;
        const else_jump = blockJump(f, t.else_block) orelse continue;
        const join = then_jump.jumpTarget();
        if (join != else_jump.jumpTarget()) continue;
        if (join == 0 or join == h or join == t.then_block or join == t.else_block or join >= block_count) continue;

        const join_args = f.blockArgCount(join);
        if (then_jump.extra(f).len != join_args or else_jump.extra(f).len != join_args) continue;

        if (!blockIsSpeculatable(f, t.then_block, allow_slot_read)) continue;
        if (!blockIsSpeculatable(f, t.else_block, allow_slot_read)) continue;

        return .{
            .head = h,
            .then_block = t.then_block,
            .else_block = t.else_block,
            .join = join,
            .cond = branch.operand(),
            .merge_join = cfg.predCount(join) == 2,
        };
    }
    return null;
}

fn blockJump(f: *const ssa.Function, block: ssa.BlockId) ?ssa.Op {
    const end = f.blockEnd(block);
    if (end <= f.blockStart(block)) return null;
    const term = f.codes.items[end - 1];
    return if (term.tag == .jump) term else null;
}

fn blockIsSpeculatable(f: *const ssa.Function, block: ssa.BlockId, allow_slot_read: bool) bool {
    const start = f.blockStart(block);
    const end = f.blockEnd(block);
    if (end <= start) return false;
    for (start..end - 1) |oi| {
        if (!f.codes.items[oi].isSpeculatable(f.types.items[oi], allow_slot_read)) return false;
    }
    return true;
}

fn foldDiamond(
    program: *ssa.Program,
    fi: u32,
    rpo: []const ssa.BlockId,
    d: Diamond,
) !void {
    const a = program.allocator;
    var rw = try ssa.Rewriter.init(program, fi);
    defer rw.deinit();
    const f = rw.src();

    const block_map = try a.alloc(ssa.BlockId, f.block_starts.items.len);
    defer a.free(block_map);
    @memset(block_map, std.math.maxInt(ssa.BlockId));

    var terminators: std.ArrayList(ssa.ValueId) = .empty;
    defer terminators.deinit(a);

    // Emit reachable blocks in RPO order so every dominator is already remapped before its uses.
    for (rpo) |b| {
        if (b == d.then_block or b == d.else_block) continue;
        if (d.merge_join and b == d.join) continue;

        block_map[b] = try rw.startBlock();
        if (b != d.head) {
            const b_start = f.blockStart(b);
            const b_end = f.blockEnd(b);
            try rw.copyRange(b_start, b_end);
            if (b_end > b_start) {
                const last = b_end - 1;
                const tag = f.codes.items[last].tag;
                if (tag == .branch or tag == .jump) try terminators.append(a, rw.remap[last]);
            }
            continue;
        }

        try rw.copyRange(f.blockStart(d.head), f.blockEnd(d.head) - 1);
        try rw.copyRange(f.blockStart(d.then_block), f.blockEnd(d.then_block) - 1);
        try rw.copyRange(f.blockStart(d.else_block), f.blockEnd(d.else_block) - 1);

        const then_args = f.codes.items[f.blockEnd(d.then_block) - 1].extra(f);
        const else_args = f.codes.items[f.blockEnd(d.else_block) - 1].extra(f);
        const join_start = f.blockStart(d.join);
        const join_args = f.blockArgCount(d.join);

        const selected = try a.alloc(ssa.ValueId, join_args);
        defer a.free(selected);
        for (0..join_args) |lane| {
            const tv = rw.remap[then_args[lane]];
            const ev = rw.remap[else_args[lane]];
            selected[lane] = if (tv == ev)
                tv
            else
                try rw.addOp(.{
                    .tag = .select,
                    .a = rw.remap[d.cond],
                    .b = tv,
                    .c = ev,
                }, f.origins.items[join_start + lane], f.types.items[join_start + lane]);
        }

        if (d.merge_join) {
            for (0..join_args) |lane| rw.remap[join_start + lane] = selected[lane];
            const j_end = f.blockEnd(d.join);
            try rw.copyRange(join_start + join_args, j_end);
            if (j_end > join_start + join_args) {
                const last = j_end - 1;
                const tag = f.codes.items[last].tag;
                if (tag == .branch or tag == .jump) try terminators.append(a, rw.remap[last]);
            }
        } else {
            const args_extra = try rw.addExtra(selected);
            const j_id = try rw.addOp(.{
                .tag = .jump,
                .b = args_extra,
                .c = join_args,
                .data = d.join,
            }, f.origins.items[f.blockEnd(d.head) - 1], .void);
            try terminators.append(a, j_id);
        }
    }

    rw.remapTerminators(terminators.items, block_map);
    rw.commit();
}
