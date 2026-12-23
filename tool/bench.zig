//! Scale benchmark for large table literals (`zig build bench`).
//!
//! Generates a 10-column table of `--rows` rows plus two aggregates, compiles and runs it via
//! `Workspace`, and reports wall time and peak live heap (measured with a counting allocator).
//! Release builds exit non-zero when `--budget-ms` or `--budget-mb` is exceeded; debug builds
//! report without gating.
//!
//!   zig build bench -Doptimize=ReleaseFast
//!   zig build bench -Doptimize=ReleaseFast -- --rows 30000 --budget-ms 1000
//!   zig build bench -Doptimize=ReleaseFast -- --budget-mb 800

const std = @import("std");
const builtin = @import("builtin");
const workspace_mod = @import("kiki_lang").workspace;

const Allocator = std.mem.Allocator;

const Options = struct {
    rows: u32 = 100_000,
    budget_ms: ?u64 = 3_000,
    budget_mb: ?u64 = null,
};

const usage =
    \\usage: bench [--rows N] [--budget-ms MS|none] [--budget-mb MB|none]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    defer w.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = parseArgs(args) catch {
        try w.writeAll(usage);
        w.flush() catch {};
        std.process.exit(2);
    };

    var counting: Counting = .{ .child = init.gpa };
    const allocator = counting.allocator();

    const source = try generateDocument(allocator, options.rows);
    defer allocator.free(source);

    const result = try compileAndRun(allocator, io, source);

    try w.print(
        "scale ({s}): {d} rows x 10 cols, {d} KB source: compile {d} ms, run {d} ms, peak heap {d} MB\n",
        .{ @tagName(builtin.mode), options.rows, source.len / 1024, result.compile_ms, result.run_ms, counting.peak >> 20 },
    );
    if (result.diagnostics != 0) {
        try w.print("FAIL: the document produced {d} diagnostics; the benchmark measures a broken compile\n", .{result.diagnostics});
        w.flush() catch {};
        std.process.exit(1);
    }

    if (builtin.mode == .debug) {
        try w.writeAll("note: debug build, budgets not applied\n");
        return;
    }
    var over = false;
    if (options.budget_ms) |budget| if (result.compile_ms > budget) {
        try w.print("FAIL: compile {d} ms exceeds the {d} ms budget\n", .{ result.compile_ms, budget });
        over = true;
    };
    if (options.budget_mb) |budget| if ((counting.peak >> 20) > budget) {
        try w.print("FAIL: peak heap {d} MB exceeds the {d} MB budget\n", .{ counting.peak >> 20, budget });
        over = true;
    };
    if (over) {
        w.flush() catch {};
        std.process.exit(1);
    }
}

fn parseArgs(args: []const []const u8) !Options {
    var options: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else return error.MissingValue;
        if (std.mem.eql(u8, arg, "--rows")) {
            options.rows = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--budget-ms")) {
            options.budget_ms = try parseBudget(value);
        } else if (std.mem.eql(u8, arg, "--budget-mb")) {
            options.budget_mb = try parseBudget(value);
        } else return error.UnknownFlag;
        i += 1;
    }
    return options;
}

fn parseBudget(value: []const u8) !?u64 {
    if (std.mem.eql(u8, value, "none")) return null;
    return try std.fmt.parseInt(u64, value, 10);
}

/// Generates a 10-column table literal mixing keys, quoted strings, dates, emails,
/// barewords, and booleans.
fn generateDocument(allocator: Allocator, rows: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @as(usize, rows) * 140 + 256);
    const header = "> t = |Id  Child  :date Born  Guardian  :email Email  Phone  Stage  :bool Sibling  :bool Deposit  Notes|\n";
    try out.appendSlice(allocator, header);
    const stages = [_][]const u8{ "Enrolled", "Waitlist", "Applied", "Inquiry", "Declined" };
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var i: u32 = 1;
    while (i <= rows) : (i += 1) {
        try out.print(
            allocator,
            "      {d}  \"Child {d}\"  2023-0{d}-1{d}  \"Guardian {d}\"  g{d}@example.com  \"(415) 555-{d:0>4}\"  {s}  {s}  {s}  \"note {d}\"\n",
            .{
                i,                               i,
                random.intRangeAtMost(u8, 1, 9), random.intRangeAtMost(u8, 0, 9),
                i,                               i,
                i % 10_000,                      stages[i % stages.len],
                boolWord(i % 7 == 0),            boolWord(i % 3 == 0),
                i,
            },
        );
    }
    try out.appendSlice(allocator, "\nCount: \\(t |> aggregate count)\n\n> t |> filter Stage == \"Waitlist\" |> aggregate count\n");
    return out.toOwnedSlice(allocator);
}

fn boolWord(value: bool) []const u8 {
    return if (value) "true" else "false";
}

const Result = struct {
    compile_ms: u64,
    run_ms: u64,
    diagnostics: usize,
};

/// The CLI's render path without the rendering: create the file in a fresh workspace, compile
/// it, run every cell to idle.
fn compileAndRun(allocator: Allocator, io: std.Io, source: []const u8) !Result {
    var workspace = try workspace_mod.Workspace.initOwned(allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("bench.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();

    var timer = Timer.begin(io);
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(allocator);
    const compile_ns = timer.read();

    timer = Timer.begin(io);
    try workspace.runToIdle();
    const run_ns = timer.read();

    var diagnostics: usize = 0;
    for (artifact.stageDiagnostics()) |stage| diagnostics += stage.len;

    return .{
        .compile_ms = compile_ns / std.time.ns_per_ms,
        .run_ms = run_ns / std.time.ns_per_ms,
        .diagnostics = diagnostics,
    };
}

/// Monotonic stopwatch over the Io clock.
const Timer = struct {
    io: std.Io,
    start_ns: i96,

    fn begin(io: std.Io) Timer {
        return .{ .io = io, .start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds };
    }

    fn read(self: Timer) u64 {
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        return @intCast(now - self.start_ns);
    }
};

/// Allocator wrapper that tracks live bytes and their peak.
const Counting = struct {
    child: Allocator,
    current: usize = 0,
    peak: usize = 0,

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn account(self: *Counting, old_len: usize, new_len: usize) void {
        self.current = self.current + new_len - old_len;
        if (self.current > self.peak) self.peak = self.current;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.account(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, alignment, new_len, ra)) return false;
        self.account(mem.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(mem, alignment, new_len, ra) orelse return null;
        self.account(mem.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, alignment, ra);
        self.account(mem.len, 0);
    }
};
