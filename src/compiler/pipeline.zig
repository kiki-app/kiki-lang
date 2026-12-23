//! SSA optimization and lowering pipeline: orchestrates `inline -> blend -> plan -> kernel -> optimize`,
//! with optional per-pass snapshot logging for `kiki debug --stage`.

const std = @import("std");
const builtin = @import("builtin");
const ssa = @import("../ir/ssa.zig");
const ssa_verify = @import("../ir/ssa_verify.zig");
const type_table = @import("../runtime/type_table.zig");
const inline_pass = @import("inline.zig");
const blend_pass = @import("blend.zig");
const plan_opt = @import("plan_opt.zig");
const plan_lower = @import("plan_lower.zig");
const optimize = @import("optimize.zig");

/// A record of the SSA after each lowering/optimization pass, for kiki debug --stage. A pass that
/// leaves the program unchanged stores no snapshot (program == null) so the debug report can
/// collapse no-op runs; only passes that actually rewrote the program carry a clone. Built only when
/// recording is requested; production runs the passes in place with no snapshots.
pub const PassLog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    last_hash: u64 = 0,

    pub const Entry = struct { name: []const u8, program: ?ssa.Program };

    pub fn deinit(self: *PassLog) void {
        for (self.entries.items) |*e| if (e.program) |*p| p.deinit();
        self.entries.deinit(self.allocator);
    }

    fn record(self: *PassLog, name: []const u8, program: *const ssa.Program) !void {
        const h = hashProgram(program);
        if (self.entries.items.len != 0 and h == self.last_hash) {
            try self.entries.append(self.allocator, .{ .name = name, .program = null });
        } else {
            var copy = try program.clone(self.allocator);
            errdefer copy.deinit();
            try self.entries.append(self.allocator, .{ .name = name, .program = copy });
            self.last_hash = h;
        }
    }
};

/// A structural hash over the semantic fields of every op (origins, being source metadata, are
/// skipped): equal across a pass that didn't rewrite the program, so PassLog can detect a no-op.
fn hashProgram(program: *const ssa.Program) u64 {
    var h = std.hash.Wyhash.init(0);
    for (program.functions.items) |*f| {
        const header = [_]u64{ f.codes.items.len, f.effects.bits(), f.block_starts.items.len };
        h.update(std.mem.sliceAsBytes(&header));
        for (f.codes.items) |op| {
            const fields = [_]u64{ @backingInt(op.tag), op.a, op.b, op.c, op.data };
            h.update(std.mem.sliceAsBytes(&fields));
        }
        h.update(std.mem.sliceAsBytes(f.types.items));
        h.update(std.mem.sliceAsBytes(f.block_starts.items));
        h.update(std.mem.sliceAsBytes(f.extra.items));
    }
    const plan_count: u64 = program.plans.items.len;
    h.update(std.mem.asBytes(&plan_count));
    for (program.plans.items) |*p| p.hash(&h);
    return h.final();
}

/// The lowered program emit consumes, plus an optional per-pass log for debug.
pub const Output = struct {
    program: ssa.Program,
    log: ?PassLog,

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        _ = allocator;
        self.program.deinit();
        if (self.log) |*l| l.deinit();
    }

    /// The program as it stood after the named pass (a no-op pass returns the prior snapshot). Null
    /// if recording was off or the name isn't in the log. For tests/tools inspecting a stage.
    pub fn at(self: *const Output, name: []const u8) ?*const ssa.Program {
        const log = if (self.log) |*l| l else return null;
        var latest: ?*const ssa.Program = null;
        for (log.entries.items) |*e| {
            if (e.program) |*p| latest = p;
            if (std.mem.eql(u8, e.name, name)) return latest;
        }
        return null;
    }
};

fn debugVerify(program: *const ssa.Program, phase: ssa_verify.Phase, stage: []const u8, allocator: std.mem.Allocator) void {
    if (comptime (builtin.is_test or builtin.mode == .debug)) {
        ssa_verify.verifyPhase(program, phase, allocator) catch |err| {
            std.debug.panic("SSA verification failed after {s}: {}", .{ stage, err });
        };
    }
}

/// Runs the SSA pipeline in place: `inline -> blend -> plan -> kernel -> optimize`.
/// When `record` is false, takes ownership of `lowered` (resetting it to empty) so production
/// compiles avoid a full SSA clone; when `record` is true, operates on a clone and snapshots each
/// phase (no-ops collapsed) for `kiki debug --stage`.
pub fn run(
    lowered: *ssa.Program,
    types: *const type_table.Table,
    allocator: std.mem.Allocator,
    record: bool,
) !Output {
    var program = if (record) try lowered.clone(allocator) else blk: {
        const moved = lowered.*;
        lowered.* = .init(allocator);
        break :blk moved;
    };
    errdefer program.deinit();
    debugVerify(&program, .pre_kernel, "lower", allocator);
    var log: ?PassLog = if (record) .{ .allocator = allocator } else null;
    errdefer if (log) |*l| l.deinit();
    if (log) |*l| try l.record("lower", &program);

    try inline_pass.run(&program);
    _ = try program.pruneUnreachable(null);
    debugVerify(&program, .pre_kernel, "inline", allocator);
    if (log) |*l| try l.record("inline", &program);

    try blend_pass.run(&program);
    debugVerify(&program, .pre_kernel, "blend", allocator);
    if (log) |*l| try l.record("blend", &program);

    try plan_opt.run(&program, types, allocator);
    debugVerify(&program, .pre_kernel, "plan", allocator);
    if (log) |*l| try l.record("plan", &program);

    try plan_lower.run(&program, types, allocator);
    _ = try program.pruneUnreachable(null);
    debugVerify(&program, .post_kernel, "kernel", allocator);
    if (log) |*l| try l.record("kernel", &program);

    try optimize.run(&program);
    debugVerify(&program, .post_kernel, "optimize", allocator);
    if (log) |*l| try l.record("optimize", &program);

    return .{ .program = program, .log = log };
}
