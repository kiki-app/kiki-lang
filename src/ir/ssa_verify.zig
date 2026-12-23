//! Structural, CFG, extra-payload, and strict SSA dominance verifier for `ssa.Program`.
//! Run after every SSA pass in debug and test builds to catch malformed IR immediately.

const std = @import("std");
const plan = @import("plan.zig");
const ssa = @import("ssa.zig");
const ssa_cfg = @import("ssa_cfg.zig");

const Function = ssa.Function;
const Op = ssa.Op;
const Program = ssa.Program;

pub const Phase = enum {
    pre_kernel,
    post_kernel,
};

pub const VerifyError = error{
    LengthMismatch,
    EmptyBlockStarts,
    BadBlockStart,
    MisplacedArg,
    MidBlockTerminator,
    MissingTerminator,
    EmptyTargetBlock,
    InvalidBranchTarget,
    BranchTargetHasArgs,
    InvalidJumpTarget,
    JumpArgCountMismatch,
    InvalidFunctionIndex,
    InvalidPlanId,
    MalformedPlan,
    UnloweredPlan,
    ExtraOutOfBounds,
    MalformedExtraPayload,
    OperandOutOfBounds,
    InvalidOperand,
    DominanceViolation,
    OutOfMemory,
};

pub fn verify(program: *const Program, allocator: std.mem.Allocator) VerifyError!void {
    return verifyPhase(program, .pre_kernel, allocator);
}

pub fn verifyPhase(program: *const Program, phase: Phase, allocator: std.mem.Allocator) VerifyError!void {
    const fn_count: u32 = @intCast(program.functions.items.len);
    for (program.functions.items) |*func| {
        try verifyFunction(program, func, fn_count, phase, allocator);
    }
}

pub fn verifyFunction(
    program: *const Program,
    func: *const Function,
    fn_count: u32,
    phase: Phase,
    allocator: std.mem.Allocator,
) VerifyError!void {
    const n = func.codes.items.len;
    if (func.types.items.len != n or func.origins.items.len != n) return error.LengthMismatch;
    const starts = func.block_starts.items;
    if (starts.len == 0) return error.EmptyBlockStarts;
    if (starts[0] != 0) return error.BadBlockStart;
    for (starts, 0..) |s, bi| {
        if (s > n) return error.BadBlockStart;
        if (bi > 0 and s < starts[bi - 1]) return error.BadBlockStart;
    }

    const block_count: u32 = @intCast(starts.len);
    const extra_len = func.extra.items.len;

    // 1. Check per-block layout, extra payload bounds, closure targets, and terminator targets.
    for (0..block_count) |bi| {
        const b_start = func.blockStart(@intCast(bi));
        const b_end = func.blockEnd(@intCast(bi));
        if (b_start == b_end) {
            // Block 0 may only be empty when the entire function is empty (e.g. a failed cell).
            // Unreachable empty blocks are tolerated, while reachable ones are rejected at targets.
            if (bi == 0 and n != 0) return error.MissingTerminator;
            continue;
        }
        var seen_non_arg = false;
        var oi = b_start;
        while (oi < b_end) : (oi += 1) {
            const op = func.codes.items[oi];
            const trait = ssa.info(op.tag);
            if (op.tag == .arg) {
                if (seen_non_arg) return error.MisplacedArg;
            } else {
                seen_non_arg = true;
            }
            if (trait.terminator and oi + 1 != b_end) return error.MidBlockTerminator;
            if (!trait.terminator and oi + 1 == b_end) return error.MissingTerminator;

            try verifyOpExtra(func, op, extra_len);

            switch (op.tag) {
                .closure => if (op.funcIndex() >= fn_count) return error.InvalidFunctionIndex,
                .exec_plan => {
                    if (phase == .post_kernel) return error.UnloweredPlan;
                    const pid = op.planId();
                    if (pid >= program.plans.items.len) return error.InvalidPlanId;
                    try verifyPlan(&program.plans.items[pid], op.c, fn_count, allocator);
                },
                .branch => {
                    const t = op.branchTargets();
                    if (t.then_block >= block_count or t.else_block >= block_count) return error.InvalidBranchTarget;
                    if (func.blockStart(t.then_block) == func.blockEnd(t.then_block) or
                        func.blockStart(t.else_block) == func.blockEnd(t.else_block)) return error.EmptyTargetBlock;
                    if (func.blockArgCount(t.then_block) != 0 or func.blockArgCount(t.else_block) != 0) return error.BranchTargetHasArgs;
                },
                .jump => {
                    const j = op.jump(func);
                    if (j.target >= block_count) return error.InvalidJumpTarget;
                    if (func.blockStart(j.target) == func.blockEnd(j.target)) return error.EmptyTargetBlock;
                    if (j.args.len != func.blockArgCount(j.target)) return error.JumpArgCountMismatch;
                },
                else => {},
            }
        }
    }

    // 2. Check operand bounds and value-producing invariants across all ops (including dead blocks).
    for (func.codes.items) |op| {
        if (op.tag == .handle_pop) {
            if (op.a >= n or op.b >= n) return error.OperandOutOfBounds;
            if (!ssa.info(func.codes.items[op.a].tag).produces_value) return error.InvalidOperand;
            if (func.codes.items[op.b].tag != .handle_push) return error.InvalidOperand;
            continue;
        }
        var it = func.iterateValuesConst(op);
        while (it.next()) |v| {
            if (v >= n) return error.OperandOutOfBounds;
            if (!ssa.info(func.codes.items[v].tag).produces_value) return error.InvalidOperand;
        }
    }

    // 3. Check strict SSA dominance across reachable blocks.
    if (block_count == 1) {
        for (func.codes.items, 0..) |op, oi| {
            var it = func.iterateValuesConst(op);
            while (it.next()) |v| {
                if (v >= oi) return error.DominanceViolation;
            }
        }
        return;
    }

    const block_of = try allocator.alloc(u32, n);
    defer allocator.free(block_of);
    for (0..block_count) |bi| {
        const b_start = func.blockStart(@intCast(bi));
        const b_end = func.blockEnd(@intCast(bi));
        @memset(block_of[b_start..b_end], @intCast(bi));
    }

    var doms = try ssa_cfg.Dominators.compute(func, allocator);
    defer doms.deinit(allocator);

    for (doms.rpo) |b| {
        const b_start = func.blockStart(b);
        const b_end = func.blockEnd(b);
        var oi = b_start;
        while (oi < b_end) : (oi += 1) {
            var it = func.iterateValuesConst(func.codes.items[oi]);
            while (it.next()) |v| {
                const def_block = block_of[v];
                if (def_block == b) {
                    if (v >= oi) return error.DominanceViolation;
                } else {
                    if (!doms.dominates(def_block, b)) return error.DominanceViolation;
                }
            }
        }
    }
}

fn verifyOpExtra(func: *const Function, op: Op, extra_len: usize) VerifyError!void {
    switch (ssa.info(op.tag).extra) {
        .none => {},
        .values => {
            if (@as(usize, op.b) + @as(usize, op.c) > extra_len) return error.ExtraOutOfBounds;
            switch (op.tag) {
                .make_table_cols => if (op.c < 1 or (op.c - 1) % 3 != 0) return error.MalformedExtraPayload,
                .col_match, .col_nest => if (op.c % 2 != 0) return error.MalformedExtraPayload,
                .col_nest_join => {
                    const two_m = @as(usize, op.a) * 2;
                    if (op.c < two_m or (op.c - two_m) % 2 != 0) return error.MalformedExtraPayload;
                },
                else => {},
            }
        },
        .data_only => {
            if (@as(usize, op.b) + @as(usize, op.c) > extra_len) return error.ExtraOutOfBounds;
        },
        .const_list => {
            if (@as(usize, op.b) + @as(usize, op.c) > extra_len) return error.ExtraOutOfBounds;
            if (op.c < 1) return error.MalformedExtraPayload;
            const pair_len: usize = func.extra.items[op.b];
            if (pair_len % 2 != 0) return error.MalformedExtraPayload;
            const expected = 1 + pair_len + (pair_len / 2 + 31) / 32;
            if (expected != op.c) return error.MalformedExtraPayload;
        },
        .const_table => {
            if (@as(usize, op.b) + @as(usize, op.c) > extra_len) return error.ExtraOutOfBounds;
            if (op.c < 2) return error.MalformedExtraPayload;
            const rk_len: usize = func.extra.items[op.b];
            if (2 + rk_len > op.c) return error.MalformedExtraPayload;
            const pair_len: usize = func.extra.items[op.b + 1 + rk_len];
            if (pair_len % 2 != 0) return error.MalformedExtraPayload;
            const expected = 2 + rk_len + pair_len + (pair_len / 2 + 31) / 32;
            if (expected != op.c) return error.MalformedExtraPayload;
        },
        .make_table => {
            if (@as(usize, op.b) + @as(usize, op.c) > extra_len) return error.ExtraOutOfBounds;
            if (op.c < 1) return error.MalformedExtraPayload;
            const rk_len: usize = func.extra.items[op.b];
            if (1 + rk_len > op.c) return error.MalformedExtraPayload;
        },
    }
}

fn verifyRowExpr(p: *const plan.Plan, expr: plan.RowExpr, input_count: u32, fn_count: u32) VerifyError!void {
    if (expr.func_index >= fn_count) return error.InvalidFunctionIndex;
    if (!expr.captures.inBounds(p.captures.items.len)) return error.MalformedPlan;
    for (expr.captures.slice(p.captures.items)) |slot| {
        if (slot >= input_count) return error.MalformedPlan;
    }
}

fn verifyPlan(p: *const plan.Plan, operand_count: u32, fn_count: u32, allocator: std.mem.Allocator) VerifyError!void {
    if (p.nodes.items.len != p.origins.items.len) return error.MalformedPlan;
    if (p.input_count != operand_count) return error.MalformedPlan;
    if (p.root == plan.no_node or p.root >= p.nodes.items.len) return error.MalformedPlan;

    // 0 = unvisited, 1 = visiting (cycle check), 2 = visited
    const state = try allocator.alloc(u8, p.nodes.items.len);
    defer allocator.free(state);
    @memset(state, 0);
    try verifyPlanNode(p, p.root, operand_count, fn_count, state);
}

fn verifyPlanNode(
    p: *const plan.Plan,
    node_id: plan.NodeId,
    input_count: u32,
    fn_count: u32,
    state: []u8,
) VerifyError!void {
    if (node_id >= p.nodes.items.len) return error.MalformedPlan;
    if (state[node_id] == 1) return error.MalformedPlan;
    if (state[node_id] == 2) return;
    state[node_id] = 1;
    switch (p.nodes.items[node_id]) {
        .scan => |s| {
            if (s.input >= input_count) return error.MalformedPlan;
        },
        .filter => |f| {
            try verifyPlanNode(p, f.input, input_count, fn_count, state);
            try verifyRowExpr(p, f.predicate, input_count, fn_count);
        },
        .map => |m| {
            try verifyPlanNode(p, m.input, input_count, fn_count, state);
            try verifyRowExpr(p, m.func, input_count, fn_count);
        },
        .project => |pr| {
            try verifyPlanNode(p, pr.input, input_count, fn_count, state);
            if (!pr.cols.inBounds(p.project_cols.items.len)) return error.MalformedPlan;
            const cols = pr.cols.slice(p.project_cols.items);
            for (cols, 0..) |c, ci| {
                if (c.out_slot >= cols.len) return error.MalformedPlan;
                if (c.presentation != plan.no_input and c.presentation >= input_count) return error.MalformedPlan;
                if (!c.deps.inBounds(p.deps.items.len)) return error.MalformedPlan;
                for (c.deps.slice(p.deps.items)) |dep| {
                    if (dep >= ci) return error.MalformedPlan;
                }
                switch (c.value) {
                    .pick => {},
                    .expr => |e| try verifyRowExpr(p, e, input_count, fn_count),
                }
            }
        },
        .project_row => |pr| {
            try verifyPlanNode(p, pr.input, input_count, fn_count, state);
            try verifyRowExpr(p, pr.func, input_count, fn_count);
        },
        .sort => |s| {
            try verifyPlanNode(p, s.input, input_count, fn_count, state);
            if (!s.keys.inBounds(p.sort_keys.items.len)) return error.MalformedPlan;
            for (s.keys.slice(p.sort_keys.items)) |k| {
                try verifyRowExpr(p, k.expr, input_count, fn_count);
            }
        },
        .aggregate => |a| {
            try verifyPlanNode(p, a.input, input_count, fn_count, state);
            if (a.value) |e| try verifyRowExpr(p, e, input_count, fn_count);
        },
        .group => |g| {
            try verifyPlanNode(p, g.input, input_count, fn_count, state);
            if (!g.fields.inBounds(p.group_fields.items.len)) return error.MalformedPlan;
            for (g.fields.slice(p.group_fields.items)) |field| {
                switch (field) {
                    .key => |e| try verifyRowExpr(p, e, input_count, fn_count),
                    .aggregate => |ag| if (ag.value) |e| try verifyRowExpr(p, e, input_count, fn_count),
                    .nest => {},
                }
            }
        },
        .running => |r| {
            try verifyPlanNode(p, r.input, input_count, fn_count, state);
            if (!r.fields.inBounds(p.running_fields.items.len)) return error.MalformedPlan;
            if (!r.keys.inBounds(p.key_exprs.items.len)) return error.MalformedPlan;
            for (r.fields.slice(p.running_fields.items)) |field| {
                switch (field) {
                    .keep => {},
                    .aggregate => |ag| if (ag.value) |e| try verifyRowExpr(p, e, input_count, fn_count),
                }
            }
            for (r.keys.slice(p.key_exprs.items)) |k| {
                try verifyRowExpr(p, k.expr, input_count, fn_count);
            }
        },
        .distinct => |d| {
            try verifyPlanNode(p, d.input, input_count, fn_count, state);
        },
        .join => |j| {
            try verifyPlanNode(p, j.left, input_count, fn_count, state);
            try verifyPlanNode(p, j.right, input_count, fn_count, state);
            if (!j.keys.inBounds(p.join_keys.items.len)) return error.MalformedPlan;
        },
    }
    state[node_id] = 2;
}

test "ssa blocks merge through block arguments" {
    var program = Program.init(std.testing.allocator);
    defer program.deinit();

    const function = try program.addFunction(.{});
    const cond = try program.addOp(function, .{ .tag = .const_val, .data = 1 }, .root, .bool);
    const branch = try program.addOp(function, .{ .tag = .branch, .a = cond }, .root, .void);

    const then_block = try program.startBlock(function);
    const then_value = try program.addOp(function, .{ .tag = .const_val, .data = 1 }, .root, .int);
    const then_args = try program.addExtra(function, &.{then_value});
    _ = try program.addOp(function, .{ .tag = .jump, .b = then_args, .c = 1, .data = 3 }, .root, .void);

    const else_block = try program.startBlock(function);
    const else_value = try program.addOp(function, .{ .tag = .const_val, .data = 2 }, .root, .int);
    const else_args = try program.addExtra(function, &.{else_value});
    _ = try program.addOp(function, .{ .tag = .jump, .b = else_args, .c = 1, .data = 3 }, .root, .void);

    const join_block = try program.startBlock(function);
    const result = try program.addArg(function, .int);
    _ = try program.addOp(function, .{ .tag = .ret, .a = result }, .root, .void);

    const func = &program.functions.items[0];
    func.codes.items[branch].b = then_block;
    func.codes.items[branch].c = else_block;

    try verify(&program, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), func.block_starts.items.len);
    try std.testing.expectEqual(result, func.blockStart(join_block));
    try std.testing.expectEqual(ssa.OpTag.arg, func.codes.items[result].tag);
    try std.testing.expectEqual(ssa.TypeId.int, func.types.items[result]);
}

test "ssa verify rejects dominance violation, bad jump arity, empty targets, and non-value operands" {
    const allocator = std.testing.allocator;

    // Non-dominating operand across sibling diamond arms.
    var bad_dom = Program.init(allocator);
    defer bad_dom.deinit();
    const f0 = try bad_dom.addFunction(.{});
    const cond = try bad_dom.addOp(f0, .{ .tag = .const_val, .data = 1 }, .root, .bool);
    const br = try bad_dom.addOp(f0, .{ .tag = .branch, .a = cond }, .root, .void);
    const then_b = try bad_dom.startBlock(f0);
    const then_v = try bad_dom.addOp(f0, .{ .tag = .const_val, .data = 10 }, .root, .int);
    _ = try bad_dom.addOp(f0, .{ .tag = .ret, .a = then_v }, .root, .void);
    const else_b = try bad_dom.startBlock(f0);
    _ = try bad_dom.addOp(f0, .{ .tag = .ret, .a = then_v }, .root, .void);
    bad_dom.functions.items[f0].codes.items[br].b = then_b;
    bad_dom.functions.items[f0].codes.items[br].c = else_b;
    try std.testing.expectError(error.DominanceViolation, verify(&bad_dom, allocator));

    // Jump passing wrong number of block arguments.
    var bad_jump = Program.init(allocator);
    defer bad_jump.deinit();
    const f1 = try bad_jump.addFunction(.{});
    const v = try bad_jump.addOp(f1, .{ .tag = .const_val, .data = 1 }, .root, .int);
    const j_extra = try bad_jump.addExtra(f1, &.{ v, v });
    _ = try bad_jump.addOp(f1, .{ .tag = .jump, .b = j_extra, .c = 2, .data = 1 }, .root, .void);
    _ = try bad_jump.startBlock(f1);
    const arg0 = try bad_jump.addArg(f1, .int);
    _ = try bad_jump.addOp(f1, .{ .tag = .ret, .a = arg0 }, .root, .void);
    try std.testing.expectError(error.JumpArgCountMismatch, verify(&bad_jump, allocator));

    // Branch targeting an empty block.
    var bad_empty = Program.init(allocator);
    defer bad_empty.deinit();
    const f2 = try bad_empty.addFunction(.{});
    const c2 = try bad_empty.addOp(f2, .{ .tag = .const_val, .data = 1 }, .root, .bool);
    const br2 = try bad_empty.addOp(f2, .{ .tag = .branch, .a = c2 }, .root, .void);
    const empty_b = try bad_empty.startBlock(f2);
    const live_b = try bad_empty.startBlock(f2);
    _ = try bad_empty.addOp(f2, .{ .tag = .ret, .a = c2 }, .root, .void);
    bad_empty.functions.items[f2].codes.items[br2].b = empty_b;
    bad_empty.functions.items[f2].codes.items[br2].c = live_b;
    try std.testing.expectError(error.EmptyTargetBlock, verify(&bad_empty, allocator));

    // Referencing a non-value-producing op (`set_slot`) as an operand.
    var bad_val = Program.init(allocator);
    defer bad_val.deinit();
    const f3 = try bad_val.addFunction(.{});
    const v3 = try bad_val.addOp(f3, .{ .tag = .const_val, .data = 5 }, .root, .int);
    const s3 = try bad_val.addOp(f3, .{ .tag = .set_slot, .a = v3, .data = 0 }, .root, .void);
    _ = try bad_val.addOp(f3, .{ .tag = .ret, .a = s3 }, .root, .void);
    try std.testing.expectError(error.InvalidOperand, verify(&bad_val, allocator));
}
