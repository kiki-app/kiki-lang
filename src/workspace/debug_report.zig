//! Pipeline stage selection and debug report formatting (`kiki debug --stage`).

const std = @import("std");
const artifact_mod = @import("artifact.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const core = @import("../ir/core.zig");
const typed = @import("../ir/typed.zig");
const ssa_format = @import("../ir/ssa_format.zig");
const debug_ir = @import("../ir/debug.zig");
const asm_mod = @import("../runtime/asm.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const type_table = @import("../runtime/type_table.zig");
const diagnostic = @import("../compiler/diagnostic.zig");

const Artifact = artifact_mod.Artifact;

pub const DebugContext = struct {
    allocator: std.mem.Allocator,
    symbols: *const symbol_table.Table,
    types: *const type_table.Table,
    scheduler: *const scheduler_mod.Scheduler,
};

/// Debug-report sections, in pipeline order. --stage selects a subset as a comma-list of names
/// or inclusive lo..hi ranges (e.g. syntax..typed,bytecode).
/// Prints (and clears) a collapsed [a, b, c: no change] line for a run of no-op passes.
fn flushNoChange(writer: *std.Io.Writer, pending: *std.ArrayList([]const u8)) !void {
    if (pending.items.len == 0) return;
    try writer.writeAll("[");
    for (pending.items, 0..) |name, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll(name);
    }
    try writer.writeAll(": no change]\n");
    pending.clearRetainingCapacity();
}

pub const Stage = enum {
    source,
    syntax,
    core,
    typed,
    // SSA pipeline passes, in order (see pipeline.run / the PassLog).
    lower,
    @"inline",
    blend,
    plan,
    kernel,
    optimize,
    bytecode,
    cells,
    output,
};

pub const StageSet = std.EnumSet(Stage);

pub fn parseStages(spec: []const u8) !StageSet {
    var set: StageSet = .empty;
    var items = std.mem.splitScalar(u8, spec, ',');
    while (items.next()) |item| {
        const token = std.mem.trim(u8, item, " ");
        if (token.len == 0) continue;
        if (std.mem.find(u8, token, "..")) |dot| {
            const lo = std.meta.stringToEnum(Stage, std.mem.trim(u8, token[0..dot], " ")) orelse
                return error.UnknownStage;
            const hi = std.meta.stringToEnum(Stage, std.mem.trim(u8, token[dot + 2 ..], " ")) orelse
                return error.UnknownStage;
            if (@backingInt(lo) > @backingInt(hi)) return error.BadStageRange;
            var i = @backingInt(lo);
            while (i <= @backingInt(hi)) : (i += 1) set.insert(@fromBackingInt(i));
        } else {
            set.insert(std.meta.stringToEnum(Stage, token) orelse return error.UnknownStage);
        }
    }
    return set;
}

pub fn formatDebug(
    debug_ctx: DebugContext,
    artifact: *const Artifact,
    source: *const source_mod.Source,
    stages: StageSet,
    writer: *std.Io.Writer,
) !void {
    const allocator = debug_ctx.allocator;
    const source_bytes = try source.copy(allocator, 0, @intCast(try source.len()));
    defer allocator.free(source_bytes);

    if (stages.contains(.source)) {
        try writer.writeAll("== source ==\n");
        try writer.writeAll(source_bytes);
        if (source_bytes.len == 0 or source_bytes[source_bytes.len - 1] != '\n') try writer.writeByte('\n');
    }

    var ctx = try debug_ir.Context.init(allocator, source_bytes, debug_ctx.symbols, debug_ctx.types, &artifact.parse.tree);
    defer ctx.deinit(allocator);

    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    if (stages.contains(.syntax)) {
        try writer.writeAll("== syntax ==\n");
        buf.clearRetainingCapacity();
        try syntax.format(&artifact.parse.tree, source_bytes, &buf.writer);
        try debug_ir.flushAligned(writer, buf.written(), 2);
    }

    if (stages.contains(.core)) if (artifact.desugar) |*output| if (output.tree.nodes.items.len > 0) {
        try writer.writeAll("== core ==\n");
        buf.clearRetainingCapacity();
        try core.format(&output.tree, &ctx, &buf.writer);
        try debug_ir.flushAligned(writer, buf.written(), 2);
    };

    if (stages.contains(.typed)) if (artifact.check) |*output| {
        try writer.writeAll("== typed ==\n");
        buf.clearRetainingCapacity();
        try typed.format(&output.tree, &ctx, &buf.writer);
        try debug_ir.flushAligned(writer, buf.written(), 2);
    };

    // SSA pipeline passes from the per-pass log: a pass that rewrote the program prints its
    // result; a run of consecutive no-op passes collapses to one [a, b: no change] line.
    if (artifact.relational) |*out| if (out.log) |*log| {
        var pending: std.ArrayList([]const u8) = .empty;
        defer pending.deinit(allocator);
        for (log.entries.items) |entry| {
            const stage = std.meta.stringToEnum(Stage, entry.name) orelse continue;
            if (!stages.contains(stage)) continue;
            if (entry.program) |*prog| {
                try flushNoChange(writer, &pending);
                try writer.print("== {s} ==\n", .{entry.name});
                buf.clearRetainingCapacity();
                try ssa_format.format(prog, &ctx, &buf.writer);
                try debug_ir.flushAligned(writer, buf.written(), 2);
            } else {
                try pending.append(allocator, entry.name);
            }
        }
        try flushNoChange(writer, &pending);
    };

    if (stages.contains(.bytecode)) {
        try writer.writeAll("== bytecode ==\n");
        buf.clearRetainingCapacity();
        for (artifact.cells.items) |cell| {
            if (debug_ctx.scheduler.cellProto(@bitCast(cell.id))) |proto| {
                try asm_mod.disassemble(&buf.writer, proto);
            }
        }
        try debug_ir.flushAligned(writer, buf.written(), 2);
    }

    if (stages.contains(.cells)) {
        try writer.writeAll("== cells ==\n");
        for (artifact.cells.items, 0..) |cell, index| {
            try writer.print("{d}: status {s} ty ", .{ index, @tagName(cell.status) });
            try debug_ctx.types.format(cell.ty, writer);
            if (debug_ctx.scheduler.value(@bitCast(cell.id))) |val| {
                try writer.print(" value {d}\n", .{val});
            } else {
                try writer.writeAll(" value -\n");
            }
        }
    }

    if (stages.contains(.output)) {
        var runtime: diagnostic.List = .empty;
        defer runtime.deinit(allocator);
        try artifact.collectRuntimeDiagnostics(allocator, debug_ctx.scheduler, &runtime);
        var lists: [6][]const diagnostic.Diagnostic = undefined;
        lists[0..5].* = artifact.stageDiagnostics();
        lists[5] = runtime.items;
        try diagnostic.formatDiagnosticLists(
            &lists,
            .{ .symbols = debug_ctx.symbols, .types = debug_ctx.types },
            source,
            &artifact.parse.tree,
            writer,
        );
    }
}
