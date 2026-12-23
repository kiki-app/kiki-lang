//! Linear-scan register allocator and parallel-copy emitter for SSA functions.
//!
//! Orders blocks in CFG reverse postorder so register reuse works regardless of block layout,
//! allocates `u16` registers `0..65534` (leaving `r0..r(P-1)` in place for entry parameters),
//! and emits cycle-breaking parallel copies for block-argument jumps.

const std = @import("std");
const bytecode = @import("../runtime/bytecode.zig");
const ssa = @import("../ir/ssa.zig");
const ssa_cfg = @import("../ir/ssa_cfg.zig");

pub const RegAlloc = struct {
    map: []bytecode.Register,
    /// Number of allocated registers (`0..65535`); scratch registers start at `count`.
    count: u32,
};

const FreeRegs = struct {
    const max_words: usize = (bytecode.max_registers_limit + 63) / 64;
    /// Word 1023 masks bit 63 so register `65535` is never allocated and `count` fits in `u16`.
    const last_word_mask: u64 = ~(@as(u64, 1) << 63);

    words: std.ArrayList(u64) = .empty,
    first_free_word: usize = 0,

    fn init(allocator: std.mem.Allocator) !FreeRegs {
        var self: FreeRegs = .{};
        try self.words.ensureTotalCapacity(allocator, 4);
        self.words.appendAssumeCapacity(~@as(u64, 0));
        return self;
    }

    fn deinit(self: *FreeRegs, allocator: std.mem.Allocator) void {
        self.words.deinit(allocator);
    }

    fn alloc(self: *FreeRegs, allocator: std.mem.Allocator) !?bytecode.Register {
        var w = self.first_free_word;
        while (w < self.words.items.len) : (w += 1) {
            const word = self.words.items[w];
            if (word == 0) continue;
            const bit = @ctz(word);
            self.words.items[w] &= ~(@as(u64, 1) << @as(u6, @intCast(bit)));
            self.first_free_word = w;
            return @intCast(w * 64 + bit);
        }
        if (self.words.items.len >= max_words) return null;
        const new_w = self.words.items.len;
        const init_word: u64 = if (new_w + 1 == max_words) last_word_mask else ~@as(u64, 0);
        try self.words.append(allocator, init_word & ~@as(u64, 1));
        self.first_free_word = new_w;
        return @intCast(new_w * 64);
    }

    fn free(self: *FreeRegs, reg: bytecode.Register) void {
        const w: usize = reg >> 6;
        self.words.items[w] |= @as(u64, 1) << @as(u6, @intCast(reg & 63));
        if (w < self.first_free_word) self.first_free_word = w;
    }
};

/// Allocates a `u16` VM register in `0..65534` for every value-producing op in `func`. Returns
/// null only when simultaneous register pressure exceeds `bytecode.max_registers_limit`.
pub fn allocate(
    allocator: std.mem.Allocator,
    func: *const ssa.Function,
) !?RegAlloc {
    const n = func.codes.items.len;
    const map = try allocator.alloc(bytecode.Register, n);
    errdefer allocator.free(map);
    @memset(map, 0);
    if (n == 0) return .{ .map = map, .count = 0 };

    var cfg = try ssa_cfg.Cfg.compute(func, allocator);
    defer cfg.deinit(allocator);

    const block_count = func.block_starts.items.len;
    const order = try allocator.alloc(u32, n);
    defer allocator.free(order);
    const pos_of = try allocator.alloc(u32, n);
    defer allocator.free(pos_of);
    const block_pos = try allocator.alloc(u32, block_count);
    defer allocator.free(block_pos);

    var cursor: u32 = 0;
    for (cfg.rpo) |b| {
        block_pos[b] = cursor;
        for (func.blockStart(b)..func.blockEnd(b)) |op_id| {
            order[cursor] = @intCast(op_id);
            pos_of[op_id] = cursor;
            cursor += 1;
        }
    }
    const reachable_ops = cursor;
    // Append unreachable blocks after RPO blocks so every op still gets a valid position.
    for (0..block_count) |b| {
        if (cfg.rpo_num[b] != std.math.maxInt(u32)) continue;
        block_pos[b] = cursor;
        for (func.blockStart(@intCast(b))..func.blockEnd(@intCast(b))) |op_id| {
            order[cursor] = @intCast(op_id);
            pos_of[op_id] = cursor;
            cursor += 1;
        }
    }
    std.debug.assert(cursor == n);

    const last_use = try allocator.alloc(u32, n);
    defer allocator.free(last_use);
    for (last_use, 0..) |*use, p| use.* = @intCast(p);

    const BackEdge = struct { target: u32, back_pos: u32 };
    var back_edges: std.ArrayList(BackEdge) = .empty;
    defer back_edges.deinit(allocator);

    for (0..n) |p| {
        const op = func.codes.items[order[p]];
        var iter = func.iterateValuesConst(op);
        while (iter.next()) |value| {
            const def_p = pos_of[value];
            last_use[def_p] = @max(last_use[def_p], @as(u32, @intCast(p)));
        }
        if (p >= reachable_ops) continue;
        switch (op.tag) {
            .branch => {
                const targets = op.branchTargets();
                const then_pos = block_pos[targets.then_block];
                const else_pos = block_pos[targets.else_block];
                if (then_pos <= p) try back_edges.append(allocator, .{ .target = then_pos, .back_pos = @intCast(p) });
                if (else_pos <= p) try back_edges.append(allocator, .{ .target = else_pos, .back_pos = @intCast(p) });
            },
            .jump => {
                const target_pos = block_pos[op.jumpTarget()];
                if (target_pos <= p) try back_edges.append(allocator, .{ .target = target_pos, .back_pos = @intCast(p) });
            },
            else => {},
        }
    }

    // Keep all block parameters of the same block mutually interfering across their arg run.
    var scan: usize = 0;
    while (scan < n) {
        if (func.codes.items[order[scan]].tag != .arg) {
            scan += 1;
            continue;
        }
        var run_end = scan;
        while (run_end + 1 < n and func.codes.items[order[run_end + 1]].tag == .arg) run_end += 1;
        for (scan..run_end + 1) |p| last_use[p] = @max(last_use[p], @as(u32, @intCast(run_end)));
        scan = run_end + 1;
    }

    // Extend live intervals across back-edges to a fixpoint: any value defined before a loop
    // header and still live at or past that header must remain live through the back-edge.
    if (back_edges.items.len > 0) {
        var changed = true;
        while (changed) {
            changed = false;
            for (back_edges.items) |edge| {
                for (0..edge.target) |p| {
                    if (!ssa.info(func.codes.items[order[p]].tag).produces_value) continue;
                    if (last_use[p] >= edge.target and last_use[p] < edge.back_pos) {
                        last_use[p] = edge.back_pos;
                        changed = true;
                    }
                }
            }
        }
    }

    const none = std.math.maxInt(u32);
    const expire_head = try allocator.alloc(u32, n);
    defer allocator.free(expire_head);
    const expire_next = try allocator.alloc(u32, n);
    defer allocator.free(expire_next);
    @memset(expire_head, none);
    for (0..n) |p| {
        if (!ssa.info(func.codes.items[order[p]].tag).produces_value) continue;
        expire_next[p] = expire_head[last_use[p]];
        expire_head[last_use[p]] = @intCast(p);
    }

    var free_regs = try FreeRegs.init(allocator);
    defer free_regs.deinit(allocator);

    var count: u32 = 0;
    for (0..n) |p| {
        if (p > 0) {
            var ep = expire_head[p - 1];
            while (ep != none) : (ep = expire_next[ep]) {
                free_regs.free(map[order[ep]]);
            }
        }
        const op_id = order[p];
        if (!ssa.info(func.codes.items[op_id].tag).produces_value) continue;
        const r = (try free_regs.alloc(allocator)) orelse {
            allocator.free(map);
            return null;
        };
        map[op_id] = r;
        count = @max(count, @as(u32, r) + 1);
    }
    return .{ .map = map, .count = count };
}

pub const CopyPair = struct { src: bytecode.Register, dst: bytecode.Register };

/// Emits a sequence of `move` instructions implementing the simultaneous assignment `pairs`,
/// using `scratch` only to break register cycles. Returns true if `scratch` was used.
pub fn emitParallelCopy(
    allocator: std.mem.Allocator,
    codes: *std.ArrayList(bytecode.Code),
    pairs: []CopyPair,
    scratch: u32,
) !bool {
    var used_scratch = false;
    var count: usize = 0;
    for (pairs) |pair| {
        if (pair.src != pair.dst) {
            pairs[count] = pair;
            count += 1;
        }
    }
    var pending = pairs[0..count];
    while (pending.len > 0) {
        var emitted = false;
        var i: usize = 0;
        while (i < pending.len) {
            const pair = pending[i];
            const blocked = for (pending) |other| {
                if (other.src == pair.dst) break true;
            } else false;
            if (blocked) {
                i += 1;
                continue;
            }
            try codes.append(allocator, .{ .tag = .move, .a = pair.dst, .b = pair.src });
            pending[i] = pending[pending.len - 1];
            pending = pending[0 .. pending.len - 1];
            emitted = true;
        }
        if (pending.len > 0 and !emitted) {
            const source = pending[0].src;
            try codes.append(allocator, .{ .tag = .move, .a = @intCast(scratch), .b = source });
            for (pending) |*pair| {
                if (pair.src == source) pair.src = @intCast(scratch);
            }
            used_scratch = true;
        }
    }
    return used_scratch;
}
