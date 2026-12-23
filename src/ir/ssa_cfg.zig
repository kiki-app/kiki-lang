//! Control-flow graph and dominator tree over an `ssa.Function`.
//!
//! `Cfg` computes reachable reverse-postorder blocks (`rpo`) and CSR predecessor lists once;
//! `Dominators` runs Cooper-Harvey-Kennedy iterative dominance over that graph.

const std = @import("std");
const ssa = @import("ssa.zig");

const BlockId = ssa.BlockId;
const Function = ssa.Function;

pub const Cfg = struct {
    rpo: []BlockId,
    rpo_num: []u32,
    pred_offsets: []u32,
    preds: []BlockId,

    const unvisited: u32 = std.math.maxInt(u32);

    pub fn compute(func: *const Function, allocator: std.mem.Allocator) std.mem.Allocator.Error!Cfg {
        const block_count: u32 = @intCast(func.block_starts.items.len);
        const n = func.codes.items.len;

        const rpo_num = try allocator.alloc(u32, block_count);
        errdefer allocator.free(rpo_num);
        @memset(rpo_num, unvisited);

        const postorder = try allocator.alloc(BlockId, block_count);
        defer allocator.free(postorder);
        var post_len: u32 = 0;

        const Frame = struct { b: BlockId, next_edge: u8 };
        const stack = try allocator.alloc(Frame, block_count);
        defer allocator.free(stack);
        const seen = try allocator.alloc(bool, block_count);
        defer allocator.free(seen);
        @memset(seen, false);

        var sp: usize = 0;
        if (n > 0 and block_count > 0) {
            seen[0] = true;
            stack[0] = .{ .b = 0, .next_edge = 0 };
            sp = 1;
        }
        while (sp > 0) {
            var top = &stack[sp - 1];
            const b_start = func.blockStart(top.b);
            const b_end = func.blockEnd(top.b);
            var pushed = false;
            if (b_end > b_start) {
                const term = func.codes.items[b_end - 1];
                switch (term.tag) {
                    .branch => {
                        const t = term.branchTargets();
                        while (top.next_edge < 2) {
                            const succ = if (top.next_edge == 0) t.then_block else t.else_block;
                            top.next_edge += 1;
                            if (succ < block_count and !seen[succ]) {
                                seen[succ] = true;
                                stack[sp] = .{ .b = succ, .next_edge = 0 };
                                sp += 1;
                                pushed = true;
                                break;
                            }
                        }
                    },
                    .jump => {
                        if (top.next_edge == 0) {
                            top.next_edge = 1;
                            const succ = term.jumpTarget();
                            if (succ < block_count and !seen[succ]) {
                                seen[succ] = true;
                                stack[sp] = .{ .b = succ, .next_edge = 0 };
                                sp += 1;
                                pushed = true;
                            }
                        }
                    },
                    else => {},
                }
            }
            if (!pushed) {
                postorder[post_len] = top.b;
                post_len += 1;
                sp -= 1;
            }
        }

        const rpo = try allocator.alloc(BlockId, post_len);
        errdefer allocator.free(rpo);
        for (0..post_len) |i| {
            const b = postorder[post_len - 1 - i];
            rpo[i] = b;
            rpo_num[b] = @intCast(i);
        }

        const pred_counts = try allocator.alloc(u32, block_count);
        defer allocator.free(pred_counts);
        @memset(pred_counts, 0);
        for (rpo) |b| {
            const b_end = func.blockEnd(b);
            if (b_end <= func.blockStart(b)) continue;
            const term = func.codes.items[b_end - 1];
            switch (term.tag) {
                .branch => {
                    const t = term.branchTargets();
                    if (t.then_block < block_count) pred_counts[t.then_block] += 1;
                    if (t.else_block < block_count) pred_counts[t.else_block] += 1;
                },
                .jump => {
                    const target = term.jumpTarget();
                    if (target < block_count) pred_counts[target] += 1;
                },
                else => {},
            }
        }

        const pred_offsets = try allocator.alloc(u32, block_count + 1);
        errdefer allocator.free(pred_offsets);
        var total_edges: u32 = 0;
        for (0..block_count) |b| {
            pred_offsets[b] = total_edges;
            total_edges += pred_counts[b];
        }
        pred_offsets[block_count] = total_edges;

        const preds = try allocator.alloc(BlockId, total_edges);
        errdefer allocator.free(preds);
        const pred_fill = try allocator.alloc(u32, block_count);
        defer allocator.free(pred_fill);
        @memcpy(pred_fill, pred_offsets[0..block_count]);
        for (rpo) |b| {
            const b_end = func.blockEnd(b);
            if (b_end <= func.blockStart(b)) continue;
            const term = func.codes.items[b_end - 1];
            switch (term.tag) {
                .branch => {
                    const t = term.branchTargets();
                    if (t.then_block < block_count) {
                        preds[pred_fill[t.then_block]] = b;
                        pred_fill[t.then_block] += 1;
                    }
                    if (t.else_block < block_count) {
                        preds[pred_fill[t.else_block]] = b;
                        pred_fill[t.else_block] += 1;
                    }
                },
                .jump => {
                    const target = term.jumpTarget();
                    if (target < block_count) {
                        preds[pred_fill[target]] = b;
                        pred_fill[target] += 1;
                    }
                },
                else => {},
            }
        }

        return .{
            .rpo = rpo,
            .rpo_num = rpo_num,
            .pred_offsets = pred_offsets,
            .preds = preds,
        };
    }

    pub fn deinit(self: *Cfg, allocator: std.mem.Allocator) void {
        allocator.free(self.preds);
        allocator.free(self.pred_offsets);
        allocator.free(self.rpo);
        allocator.free(self.rpo_num);
        self.* = undefined;
    }

    pub fn predsOf(self: *const Cfg, block: BlockId) []const BlockId {
        return self.preds[self.pred_offsets[block]..self.pred_offsets[block + 1]];
    }

    pub fn predCount(self: *const Cfg, block: BlockId) u32 {
        return self.pred_offsets[block + 1] - self.pred_offsets[block];
    }
};

/// Cooper-Harvey-Kennedy iterative dominator tree over a function's reachable CFG blocks.
pub const Dominators = struct {
    idom: []u32,
    rpo: []BlockId,

    const unvisited: u32 = std.math.maxInt(u32);

    pub fn compute(func: *const Function, allocator: std.mem.Allocator) std.mem.Allocator.Error!Dominators {
        var cfg = try Cfg.compute(func, allocator);
        defer cfg.deinit(allocator);

        const block_count = func.block_starts.items.len;
        const idom = try allocator.alloc(u32, block_count);
        errdefer allocator.free(idom);
        @memset(idom, unvisited);
        if (cfg.rpo.len > 0) idom[0] = 0;

        var changed = true;
        while (changed) {
            changed = false;
            for (cfg.rpo) |b| {
                if (b == 0) continue;
                var new_idom: u32 = unvisited;
                for (cfg.predsOf(b)) |p| {
                    if (idom[p] == unvisited) continue;
                    if (new_idom == unvisited) {
                        new_idom = p;
                    } else {
                        new_idom = intersectDom(idom, cfg.rpo_num, p, new_idom);
                    }
                }
                if (new_idom != unvisited and idom[b] != new_idom) {
                    idom[b] = new_idom;
                    changed = true;
                }
            }
        }

        const rpo = try allocator.dupe(BlockId, cfg.rpo);
        return .{ .idom = idom, .rpo = rpo };
    }

    pub fn deinit(self: *Dominators, allocator: std.mem.Allocator) void {
        allocator.free(self.idom);
        allocator.free(self.rpo);
        self.* = undefined;
    }

    pub fn dominates(self: *const Dominators, dom: BlockId, node: BlockId) bool {
        if (dom == 0 or dom == node) return true;
        if (node >= self.idom.len) return false;
        var cur = node;
        while (cur != dom) {
            const next = self.idom[cur];
            if (next == unvisited or next == cur) return false;
            cur = next;
        }
        return true;
    }
};

fn intersectDom(idom: []const u32, rpo_num: []const u32, a_in: u32, b_in: u32) u32 {
    var a = a_in;
    var b = b_in;
    while (a != b) {
        while (rpo_num[a] > rpo_num[b]) a = idom[a];
        while (rpo_num[b] > rpo_num[a]) b = idom[b];
    }
    return a;
}
