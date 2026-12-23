//! Tests for incremental compilation, cut-off, modules, mounted imports, memory caps, and diagnostics.

const std = @import("std");
const table_view = @import("../runtime/table_view.zig");
const value_format = @import("../runtime/value_format.zig");
const check = @import("../compiler/check.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const emit = @import("../compiler/emit.zig");
const lower = @import("../compiler/lower.zig");
const parse = @import("../compiler/parse.zig");
const source_mod = @import("../base/source.zig");
const typed = @import("../ir/typed.zig");
const cell_mod = @import("../compiler/cell.zig");
const ide = @import("../ide/ide.zig");
const module_mod = @import("../compiler/module.zig");
const bytecode = @import("../runtime/bytecode.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");

const Workspace = workspace_mod.Workspace;
const Artifact = workspace_mod.Artifact;
const CellStatus = workspace_mod.CellStatus;
const CellView = workspace_mod.CellView;
const ReadUrlResult = workspace_mod.ReadUrlResult;
const addTestSource = helpers.addTestSource;
const updateAndRun = helpers.updateAndRun;
const hasDiagnostic = helpers.hasDiagnostic;

test "workspace keeps pipeline output after check errors" {
    try expectCheckError("> not 1 == 2", "expected bool operand");
    try expectCheckError("> true + 1", "expected numeric operands");
    try expectCheckError("> 1 and 2", "expected bool operand");
    try expectCheckError("> true < 1", "expected numeric operands");
}

fn expectCheckError(source_text: []const u8, expected_message: []const u8) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, source_text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(artifact.check != null);
    try std.testing.expect(artifact.lower != null);
    try std.testing.expect(artifact.emit != null);
    try std.testing.expectEqual(cell_mod.CellStatus.check_error, artifact.cells.items[0].status);

    const diagnostics = artifact.check.?.diagnostics.items;
    try std.testing.expect(diagnostics.len > 0);
    try std.testing.expectEqualStrings(expected_message, diagnostics[0].displayMessage());
}

test "workspace evaluates healthy cells when another cell has check errors" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> true + 1\nhello\n> x + 2");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), artifact.cells.items.len);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[0].status);
    try std.testing.expectEqual(cell_mod.CellStatus.check_error, artifact.cells.items[1].status);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[2].status);
    try std.testing.expectEqual(@as(?u64, null), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(artifact.cells.items[2].id));
}

test "workspace evaluates healthy cells when another cell has parse errors" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> (1\nhello\n> 22");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), artifact.cells.items.len);
    try std.testing.expectEqual(@as(usize, 1), artifact.parse.diagnostics.items.len);
    try std.testing.expectEqual(cell_mod.CellStatus.parse_error, artifact.cells.items[0].status);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[1].status);
    try std.testing.expectEqual(@as(?u64, 22), workspace.cellValue(artifact.cells.items[1].id));
}

test "workspace parse recovery marks only malformed code cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 11\nhi\n> 1 @\nprose\n> 22");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), artifact.cells.items.len);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[0].status);
    try std.testing.expectEqual(cell_mod.CellStatus.parse_error, artifact.cells.items[1].status);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[2].status);
    try std.testing.expectEqual(@as(?u64, 11), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, null), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 22), workspace.cellValue(artifact.cells.items[2].id));
}

fn cellDependsOnCell(artifact: *const Artifact, cell: cell_mod.CellId, reads: cell_mod.CellId) bool {
    const checked = if (artifact.check) |*output| output else return false;
    for (checked.dependencies.items) |edge| {
        if (edge.cell == cell and edge.reads == reads) return true;
    }
    return false;
}

test "workspace records cell to def-cell dependencies from name refs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> x + 2");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const x_cell = artifact.cells.items[0].id;
    const using_cell = artifact.cells.items[1].id;

    try std.testing.expect(cellDependsOnCell(&artifact, using_cell, x_cell));
}

test "workspace records dependencies on producing cells only" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> y = x + 1\n> y + 1");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const x_cell = artifact.cells.items[0].id;
    const y_cell = artifact.cells.items[1].id;
    const result_cell = artifact.cells.items[2].id;

    try std.testing.expect(cellDependsOnCell(&artifact, y_cell, x_cell));
    try std.testing.expect(cellDependsOnCell(&artifact, result_cell, y_cell));
    try std.testing.expect(!cellDependsOnCell(&artifact, result_cell, x_cell));
}

test "workspace checker records each top-level def once" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> x + x\n> x");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), artifact.check.?.defs.items.len);
    const symbol = try workspace.symbols.intern("x");
    try std.testing.expectEqual(symbol, artifact.check.?.defs.items[0].symbol);
    try std.testing.expectEqual(artifact.cells.items[0].name, artifact.check.?.defs.items[0].symbol);
    try std.testing.expectEqual(typed.TypeId.int, artifact.check.?.defs.items[0].ty);
    try std.testing.expectEqual(artifact.cells.items[0].id, artifact.check.?.defs.items[0].cell.?);
}

const Recorder = struct {
    runs: usize = 0,
    completions: usize = 0,
    last_value: ?u64 = null,

    fn callback(context: ?*anyopaque, cell_id: bytecode.CellId, status: CellStatus) void {
        _ = cell_id;
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        switch (status) {
            .running => self.runs += 1,
            .completed => |val| {
                self.completions += 1;
                self.last_value = val;
            },
            else => {},
        }
    }
};

test "workspace preserves unrelated expensive cell across source edit" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const text =
        \\> fib = fn 0 -> 1
        \\        fn 1 -> 1
        \\        fn n -> fib (n - 1) + fib (n - 2)
        \\> 123
        \\> fib 8
    ;
    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, text);
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);

    const first_runs = recorder.runs;
    const first_fib = first.cells.items[2].id;
    const fib_view = workspace.cellView(first_fib).?;
    try std.testing.expectEqual(@as(?u64, @bitCast(@as(i64, 34))), fib_view.value);
    try std.testing.expectEqual(CellView.State.fresh, fib_view.state);

    const literal_offset: u32 = @intCast(std.mem.find(u8, text, "123").?);
    try file.delete(literal_offset, 3);
    try file.insert(literal_offset, "124");

    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    const second_fib = second.cells.items[2].id;
    try std.testing.expectEqual(first_fib, second_fib);
    // Untouched: the same value, at the same version.
    try std.testing.expectEqual(fib_view, workspace.cellView(second_fib).?);
    try std.testing.expectEqual(first_runs + 1, recorder.runs);
}

test "workspace expect pairs are independent cells with stable identity" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> 1 + 1 => 2\n> 2 + 2 => 4");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), first.cells.items.len);
    try std.testing.expectEqual(cell_mod.CellKind.expect, first.cells.items[0].kind);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(first.cells.items[0].id));
    try std.testing.expect(workspace.cellFailure(first.cells.items[1].id) == null);

    try file.delete(24, 1);
    try file.insert(24, "5");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(first.cells.items[0].id, second.cells.items[0].id);
    try std.testing.expectEqual(first.cells.items[1].id, second.cells.items[1].id);
    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    const failure = workspace.cellFailure(second.cells.items[1].id).?;
    try std.testing.expectEqual(@as(u64, 5), failure.payload[0].bits);
    try std.testing.expectEqual(@as(u64, 4), failure.payload[1].bits);
}

test "workspace re-applying an unchanged document re-runs nothing" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const source = try addTestSource(&workspace, "> 1 + 2");
    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(first.cells.items[0].id));

    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(second.cells.items[0].id));
    try std.testing.expectEqual(first.cells.items[0].id, second.cells.items[0].id);
}

test "workspace re-evaluates a cell edited in place under the same identity" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> 1 + 2");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(first.cells.items[0].id));

    try file.insert(3, "0");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(first.cells.items[0].id, second.cells.items[0].id);
    try std.testing.expectEqual(@as(?u64, 12), workspace.cellValue(second.cells.items[0].id));
}

test "workspace reflects a local def edit in dependent cells" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = 1\n> x + 2");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(first.cells.items[1].id));

    try file.delete(6, 1);
    try file.insert(6, "2");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(first.cells.items[1].id, second.cells.items[1].id);
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(second.cells.items[1].id));
}

test "workspace re-lowers a verb cell when an inlined helper's body changes" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> f = fn n -> n + 1\n> t = |:int v| 1 2 3\n> t |> aggregate sum (f v)");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 9), workspace.cellValue(first.cells.items[2].id));

    // Edit only the helper's body (n + 1 -> n + 2); its int->int signature is unchanged, but the
    // verb cell inlined the body, so it must re-lower.
    try file.delete(18, 1);
    try file.insert(18, "2");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 12), workspace.cellValue(second.cells.items[2].id));
}

test "workspace vectorizes a verb whose body calls a global-capturing helper (slot-callee inline)" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // shift closes over lim, a non-literal global, so it is slotted; the slot-callee inliner
    // resolves the slot to shift's body and inlines it (the get_slot lim travels with the splice),
    // so the verb vectorizes rather than falling back. (1+60)+(2+60)+(3+60) = 186.
    const source = try addTestSource(&workspace, "> lim = 30 + 30\n> shift = fn n -> n + lim\n> t = |:int v| 1 2 3\n> t |> aggregate sum (shift v)");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 186), workspace.cellValue(artifact.cells.items[3].id));
}

test "workspace vectorizes a verb calling a curried local-capturing helper (capture threading)" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // g = f 100 is a closure capturing the local base. The builder call folds g into a capturing
    // closure, then the verb threads the constant capture (100) in and vectorizes. Leak-checked here:
    // closure-building inlining shares the inner child prototype across cells (refcounted).
    // (1+100)+(2+100)+(3+100) = 306.
    const source = try addTestSource(&workspace, "> f = fn :int base -> fn :int x -> x + base\n> g = f 100\n> t = |:int v| 1 2 3\n> t |> aggregate sum (g v)");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 306), workspace.cellValue(artifact.cells.items[3].id));
}

test "workspace links non-literal defs through global slots" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1 + 1\n> x + 2");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    const def_proto = workspace.runtime.scheduler.cellProto(@bitCast(artifact.cells.items[0].id)).?;
    const reader_proto = workspace.runtime.scheduler.cellProto(@bitCast(artifact.cells.items[1].id)).?;
    try std.testing.expectEqualSlices(u16, &.{0}, def_proto.write_slots);
    try std.testing.expectEqualSlices(u16, &.{0}, reader_proto.read_slots);
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(artifact.cells.items[1].id));
}

test "workspace keeps literal defs inlined with no runtime cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> x + 2");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(!workspace.runtime.scheduler.contains(@bitCast(artifact.cells.items[0].id)));
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(artifact.cells.items[1].id));
}

test "workspace re-runs only the readers of an edited def" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = 1 + 1\n> x + 2\n> 100");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(first.cells.items[1].id));

    try file.delete(10, 1);
    try file.insert(10, "5");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 6), workspace.cellValue(second.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 8), workspace.cellValue(second.cells.items[1].id));
}

test "workspace leaves the def alone when only a reader is edited" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = 1 + 1\n> x + 2");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);

    try file.delete(18, 1);
    try file.insert(18, "7");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 9), workspace.cellValue(second.cells.items[1].id));
}

test "workspace cut-off: def recomputing the same value skips readers" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = 1 + 1\n> x + 2");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    try std.testing.expectEqual(@as(usize, 2), recorder.completions);

    try file.delete(6, 5);
    try file.insert(6, "2 + 0");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(usize, 4), recorder.completions);
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(second.cells.items[1].id));
}

test "workspace cut-off: object def recomputing an equal value skips readers" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = [1 2 3]\n> x.1 + 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(first.cells.items[1].id));

    try file.delete(11, 1);
    try file.insert(11, "(2 + 1)");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(usize, 4), recorder.completions);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(second.cells.items[1].id));
}

test "workspace wakes table readers when only a view.table column style changes" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const text = "> styled = (|Name| Alice) |> view.table Name = (bold Name)\n> styled";
    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, text);
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    const first_result = first.cells.items[1];
    const first_view = table_view.RuntimeTableView.init(&workspace.types, first_result.ty, workspace.cellValue(first_result.id).?).?;
    try std.testing.expectEqual(obj_mod.Mark.bold, first_view.cellView(0, 0).?.markKind());

    const style_offset: u32 = @intCast(std.mem.find(u8, text, "bold").?);
    try file.delete(style_offset, @intCast("bold".len));
    try file.insert(style_offset, "italic");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), recorder.runs);
    const second_result = second.cells.items[1];
    const second_view = table_view.RuntimeTableView.init(&workspace.types, second_result.ty, workspace.cellValue(second_result.id).?).?;
    try std.testing.expectEqual(obj_mod.Mark.italic, second_view.cellView(0, 0).?.markKind());
}

test "workspace re-runs readers when an object def changes value" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = {name = \"alice\" age = 20}\n> x.age + 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 21), workspace.cellValue(first.cells.items[1].id));

    try file.delete(28, 2);
    try file.insert(28, "30");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 31), workspace.cellValue(second.cells.items[1].id));
}

test "workspace cut-off: table def recomputing an equal value skips readers" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var recorder = Recorder{};
    workspace.runtime.scheduler.setStatusCallback(Recorder.callback, &recorder);

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> t = |Name Age| \"Alice\" (30)\n> t.0.Age + 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 31), workspace.cellValue(first.cells.items[1].id));

    try file.delete(26, 2);
    try file.insert(26, "29 + 1");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(usize, 4), recorder.completions);
    try std.testing.expectEqual(@as(?u64, 31), workspace.cellValue(second.cells.items[1].id));
}

test "workspace bakes large literal collections into prototype constants" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var source_text: std.ArrayList(u8) = .empty;
    defer source_text.deinit(std.testing.allocator);
    var tmp: [16]u8 = undefined;

    try source_text.appendSlice(std.testing.allocator, "> xs = [");
    for (0..300) |i| {
        try source_text.appendSlice(std.testing.allocator, try std.mem.print(&tmp, "{d} ", .{i}));
    }
    try source_text.appendSlice(std.testing.allocator, "]\n> xs.299\n> t = |A|");
    for (0..300) |i| {
        try source_text.appendSlice(std.testing.allocator, try std.mem.print(&tmp, " {d}", .{i}));
    }
    try source_text.appendSlice(std.testing.allocator, "\n> t.A.298");

    const source = try addTestSource(&workspace, source_text.items);
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 299), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 298), workspace.cellValue(artifact.cells.items[3].id));
}

test "large literal tables with null and negative cells stay on the constant lane" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var source_text: std.ArrayList(u8) = .empty;
    defer source_text.deinit(std.testing.allocator);
    var tmp: [32]u8 = undefined;

    // Nulls and signed values: the cell shapes every real spreadsheet import produces.
    // Far past the per-cell code budget, so this only compiles on the constant lane.
    try source_text.appendSlice(std.testing.allocator, "> t = |Name Qty|");
    for (0..300) |i| {
        const row = switch (i % 3) {
            0 => try std.mem.print(&tmp, " R{d} null", .{i}),
            1 => try std.mem.print(&tmp, " R{d} -{d}", .{ i, i }),
            else => try std.mem.print(&tmp, " R{d} {d}", .{ i, i }),
        };
        try source_text.appendSlice(std.testing.allocator, row);
    }
    try source_text.appendSlice(std.testing.allocator,
        \\
        \\> t |> aggregate count
        \\> t |> aggregate count Qty
        \\> t |> filter Qty > 0 |> aggregate count
        \\> t |> filter Qty == -7 |> aggregate count
    );

    const source = try addTestSource(&workspace, source_text.items);
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 300), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 200), workspace.cellValue(artifact.cells.items[2].id));
    try std.testing.expectEqual(@as(?u64, 100), workspace.cellValue(artifact.cells.items[3].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[4].id));
}

test "workspace runs 260 live bindings with u16 registers and closures over 64 captures" {
    // 260 simultaneously live bindings in one scope.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();

        var source_text: std.ArrayList(u8) = .empty;
        defer source_text.deinit(std.testing.allocator);
        try source_text.appendSlice(std.testing.allocator, "> x = 1\n> f = fn a ->\n");
        for (0..260) |i| {
            try source_text.print(std.testing.allocator, "    v{d} = a + {d}\n", .{ i, i });
        }
        try source_text.appendSlice(std.testing.allocator, "    v0");
        for (1..260) |i| {
            try source_text.print(std.testing.allocator, " + v{d}", .{i});
        }
        try source_text.appendSlice(std.testing.allocator, "\n> f x");

        const source = try addTestSource(&workspace, source_text.items);
        var artifact = try updateAndRun(&workspace, &source);
        defer artifact.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
        // sum_{i=0..259} (1 + i) = 260 + 260*259/2 = 33930
        try std.testing.expectEqual(@as(?u64, 33930), workspace.cellValue(artifact.cells.items[2].id));
    }

    // 2. Closures with more than 64 captures (including a heap string past slot 64) compile and run.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();

        var source_text: std.ArrayList(u8) = .empty;
        defer source_text.deinit(std.testing.allocator);
        try source_text.appendSlice(std.testing.allocator, "> x = 1\n> make = fn a ->\n");
        for (0..70) |i| {
            try source_text.print(std.testing.allocator, "    c{d} = a + {d}\n", .{ i, i });
        }
        try source_text.appendSlice(std.testing.allocator, "    tail = \"ok\"\n    fn y -> y");
        for (0..70) |i| {
            try source_text.print(std.testing.allocator, " + c{d}", .{i});
        }
        try source_text.appendSlice(std.testing.allocator, " + (if tail == \"ok\" -> 2 else -> 0)\n> f = make x\n> f 5");

        const source = try addTestSource(&workspace, source_text.items);
        var artifact = try updateAndRun(&workspace, &source);
        defer artifact.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
        try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
        try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
        // 5 + sum_{i=0..69}(1 + i) + 2 = 5 + 70 + 70*69/2 + 2 = 2492
        try std.testing.expectEqual(@as(?u64, 2492), workspace.cellValue(artifact.cells.items[3].id));
    }
}

test "workspace compiles cells with far more ops than registers" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    var source_text: std.ArrayList(u8) = .empty;
    defer source_text.deinit(std.testing.allocator);
    try source_text.appendSlice(std.testing.allocator, "> 0");
    for (0..1000) |_| {
        try source_text.appendSlice(std.testing.allocator, " + 1");
    }

    const source = try addTestSource(&workspace, source_text.items);
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 1000), workspace.cellValue(artifact.cells.items[0].id));
}

test "closure-carried slot reads invalidate their real readers exactly" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // The closure held by `pick` reads `k` inside a child prototype, so `k` is not in the
    // caller's static read_slots; runtime read recording must invalidate the caller when `k` changes.
    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0,
        \\> j = 1 + 1
        \\> k = j + 1
        \\> make = fn u -> fn x -> k * x + u
        \\> pick = if j > 0 -> make 0 else -> make 1
        \\> pick 10
    );
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    const caller = first.cells.items[first.cells.items.len - 1].id;
    try std.testing.expectEqual(@as(?u64, 30), workspace.cellValue(caller));

    try file.delete(10, 1);
    try file.insert(10, "2");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 40), workspace.cellValue(caller));
}

test "recompiling identical source keeps every cell's prototype" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0,
        \\> greet = fn name -> "hi " ++ name
        \\> greet "you"
        \\> people = |Name Age| Alice 30 Bob 25
        \\> people |> filter Age > 26 |> select Name
        \\> total = 1 + 2.5
    );
    const source = file.asConst();

    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expect(artifact.cells.items.len > 0);

    var protos: std.ArrayList(?*const bytecode.Prototype) = .empty;
    defer protos.deinit(std.testing.allocator);
    var seen: usize = 0;
    for (artifact.cells.items) |cell| {
        const proto = workspace.runtime.scheduler.cellProto(@bitCast(cell.id));
        if (proto != null) seen += 1;
        try protos.append(std.testing.allocator, proto);
    }
    try std.testing.expect(seen >= 3);

    var artifact2 = try updateAndRun(&workspace, &source);
    defer artifact2.deinit(std.testing.allocator);

    try std.testing.expectEqual(artifact.cells.items.len, artifact2.cells.items.len);
    for (artifact2.cells.items, protos.items) |cell, proto| {
        try std.testing.expectEqual(proto, workspace.runtime.scheduler.cellProto(@bitCast(cell.id)));
    }
}

test "workspace imports string exports across modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = \"yo\"");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> x.hi");
    const b_source = b.asConst();

    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const bits = workspace.cellValue(artifact.cells.items[1].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"yo\"", writer.buffered());
}

test "workspace interface lists exported defs only" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> export x = 1 + 1\n> y = 2 + 2\n> x + y");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), artifact.interface.entries.items.len);
    const entry = artifact.interface.entries.items[0];
    try std.testing.expectEqual(try workspace.symbols.intern("x"), entry.symbol);
    try std.testing.expectEqual(typed.TypeId.int, entry.ty);
    try std.testing.expect(entry.slot != null);
    try std.testing.expectEqual(artifact.interface.hash, workspace.modules.interfaceHash(artifact.module).?);
    try std.testing.expectEqual(@as(?u64, 6), workspace.cellValue(artifact.cells.items[2].id));
}

test "workspace interface hash ignores linked export body changes" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> export x = 1 + 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);

    try file.delete(13, 5);
    try file.insert(13, "2 + 3");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(first.interface.hash, second.interface.hash);
    try std.testing.expectEqual(@as(?u64, 5), workspace.cellValue(second.cells.items[0].id));
}

test "workspace interface hash tracks inlined export values" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> export x = 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(first.interface.entries.items[0].slot == null);
    try std.testing.expectEqual(@as(u64, 1), first.interface.entries.items[0].value_bits);

    try file.delete(13, 1);
    try file.insert(13, "2");
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expect(first.interface.hash != second.interface.hash);
}

test "workspace views show stale downstream values after an edit, fresh after running" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> x = 1 + 1\n> y = x + 1\n> y + 1");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);

    const x_id = first.cells.items[0].id;
    const y_id = first.cells.items[1].id;
    const reader_id = first.cells.items[2].id;
    const ids = [_]@TypeOf(x_id){ x_id, y_id, reader_id };
    var versions: [ids.len]u64 = undefined;
    for (ids, &versions, [_]?u64{ 2, 3, 4 }) |id, *version, value| {
        const view = workspace.cellView(id).?;
        try std.testing.expectEqual(value, view.value);
        try std.testing.expectEqual(CellView.State.fresh, view.state);
        version.* = view.version;
    }

    try file.delete(10, 1);
    try file.insert(10, "5");
    var second = try workspace.update(&source);
    defer second.deinit(std.testing.allocator);

    // The recompiled x drops its value; its readers keep theirs, stale. No version moves yet.
    for (ids, versions, [_]?u64{ null, 3, 4 }) |id, version, value| {
        try std.testing.expectEqual(CellView{ .value = value, .state = .stale, .version = version }, workspace.cellView(id).?);
    }

    // Each new value comes at a version its cell never had.
    try workspace.runToIdle();
    for (ids, versions, [_]?u64{ 6, 7, 8 }) |id, version, value| {
        const view = workspace.cellView(id).?;
        try std.testing.expectEqual(value, view.value);
        try std.testing.expectEqual(CellView.State.fresh, view.state);
        try std.testing.expect(view.version > version);
    }
}

test "workspace imports linked and inlined values across modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = 1 + 1\n> export lit = 10");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> x.hi + x.lit");
    const b_source = b.asConst();

    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 12), workspace.cellValue(artifact.cells.items[1].id));

    const stale = try workspace.modules.staleModules(std.testing.allocator);
    defer std.testing.allocator.free(stale);
    try std.testing.expectEqual(@as(usize, 0), stale.len);
}

test "workspace imports generic function templates across modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export id = fn x -> x");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> a = import \"a\"\n> a.id 41\n> a.id \"ok\"");
    const b_source = b.asConst();

    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 41), workspace.cellValue(artifact.cells.items[1].id));
    const bits = workspace.cellValue(artifact.cells.items[2].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"ok\"", writer.buffered());
}

test "workspace imports generic templates with private helpers and closures" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0,
        \\> offset = 10
        \\> private-double = fn x -> x + x
        \\> export plus-offset = fn x -> x + offset
        \\> export twice = fn x -> private-double x
        \\> export keep = fn x -> fn :int n -> x
    );
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> a = import \"a\"\n> a.plus-offset 5\n> a.twice 21\n> (a.keep \"ok\") 0");
    const b_source = b.asConst();

    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 15), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(artifact.cells.items[2].id));
    const bits = workspace.cellValue(artifact.cells.items[3].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"ok\"", writer.buffered());
}

test "workspace cross-module value change flows without recompiling the importer" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = 1 + 1");
    const a_source = a.asConst();
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> x.hi + 1");
    const b_source = b.asConst();

    var first = try updateAndRun(&workspace, &b_source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(first.cells.items[1].id));

    try a.delete(14, 5);
    try a.insert(14, "2 + 3");
    var edited = try updateAndRun(&workspace, &a_source);
    defer edited.deinit(std.testing.allocator);

    const stale = try workspace.modules.staleModules(std.testing.allocator);
    defer std.testing.allocator.free(stale);
    try std.testing.expectEqual(@as(usize, 0), stale.len);
    try std.testing.expectEqual(@as(?u64, 6), workspace.cellValue(first.cells.items[1].id));
}

test "workspace inlined export change marks importers stale" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export lit = 1");
    const a_source = a.asConst();
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> x.lit + 1");
    const b_source = b.asConst();

    var first = try updateAndRun(&workspace, &b_source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(first.cells.items[1].id));

    try a.delete(15, 1);
    try a.insert(15, "2");
    var edited = try updateAndRun(&workspace, &a_source);
    defer edited.deinit(std.testing.allocator);

    const stale = try workspace.modules.staleModules(std.testing.allocator);
    defer std.testing.allocator.free(stale);
    try std.testing.expectEqualSlices(module_mod.ModuleId, &.{b.id}, stale);

    var second = try updateAndRun(&workspace, &b_source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(second.cells.items[1].id));
}

test "workspace template body edit marks importers stale" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export twice = fn x -> x + x");
    const a_source = a.asConst();
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> a = import \"a\"\n> a.twice 10");
    const b_source = b.asConst();

    var first = try updateAndRun(&workspace, &b_source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 20), workspace.cellValue(first.cells.items[1].id));

    try a.delete(25, 5);
    try a.insert(25, "x + x + x");
    var edited = try updateAndRun(&workspace, &a_source);
    defer edited.deinit(std.testing.allocator);

    const stale = try workspace.modules.staleModules(std.testing.allocator);
    defer std.testing.allocator.free(stale);
    try std.testing.expectEqualSlices(module_mod.ModuleId, &.{b.id}, stale);

    var second = try updateAndRun(&workspace, &b_source);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 30), workspace.cellValue(second.cells.items[1].id));
}

test "workspace reports modules importing a module" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = 1 + 1");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> x.hi + 1");
    const b_source = b.asConst();
    const c = try workspace.repo.createFile("c.ki", 0o100644);
    try c.insert(0, "> x = import \"a\"\n> x.hi + 2");
    const c_source = c.asConst();

    var b_artifact = try updateAndRun(&workspace, &b_source);
    defer b_artifact.deinit(std.testing.allocator);
    var c_artifact = try updateAndRun(&workspace, &c_source);
    defer c_artifact.deinit(std.testing.allocator);

    const importers = try workspace.modules.modulesImporting(std.testing.allocator, a.id);
    defer std.testing.allocator.free(importers);
    try std.testing.expectEqual(@as(usize, 2), importers.len);
    try std.testing.expect(std.mem.findScalar(module_mod.ModuleId, importers, b.id) != null);
    try std.testing.expect(std.mem.findScalar(module_mod.ModuleId, importers, c.id) != null);
}

test "mounted content imports a mounted sibling the host delivers later" {
    const Host = struct {
        delivered: bool = false,

        fn read(raw: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!ReadUrlResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!std.mem.eql(u8, uri, "demo/school/records.ki")) return .{ .failed = .not_found };
            if (!self.delivered) return .pending;
            return .{ .ready = "> export seats = 6 + 8" };
        }
    };
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    var host: Host = .{};
    _ = workspace.setHost(.{ .context = &host, .read_url = Host.read, .mounted_roots = &.{"demo"} });
    defer _ = workspace.setHost(.{});

    const page = try workspace.repo.createFile("demo/school/index.ki", 0o100644);
    try page.insert(0, "> r = import \"demo/school/records\"\n> r.seats + 1");
    const page_source = page.asConst();
    // A workspace file keeps no silent copy of bundled sources: its import stays unresolved.
    const own = try workspace.repo.createFile("notes.ki", 0o100644);
    try own.insert(0, "> r = import \"demo/school/records\"");
    const own_source = own.asConst();

    {
        var artifact = try workspace.compileSource(&page_source);
        defer artifact.deinit(std.testing.allocator);
        // On its way, the page reads as loading: an info, and no error on the cell using it.
        try std.testing.expect(hasDiagnostic(&artifact, .import_loading));
        for (artifact.check.?.diagnostics.items) |item| try std.testing.expect(item.severity != .@"error");
        try std.testing.expectEqual(@as(usize, 1), workspace.modules.pendingModulePaths().len);
        try std.testing.expectEqualStrings("demo/school/records.ki", workspace.modules.pendingModulePaths()[0]);
    }
    {
        var artifact = try workspace.compileSource(&own_source);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expect(hasDiagnostic(&artifact, .unresolved_import));
        try std.testing.expectEqual(@as(usize, 1), workspace.modules.pendingModulePaths().len);
    }

    host.delivered = true;
    var artifact = try updateAndRun(&workspace, &page_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.pendingModulePaths().len);
    try std.testing.expectEqual(@as(?u64, 15), workspace.cellValue(artifact.cells.items[1].id));
}

test "a mounted chain three imports deep settles once its last module arrives" {
    // Each level arrives only after the one above it compiled, so the middle module first
    // compiles against a loading import, and the page's import of it must follow when the
    // bottom module finally lands.
    const Host = struct {
        delivered: u8 = 0,

        fn read(raw: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!ReadUrlResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, uri, "demo/shop/sales.ki")) {
                if (self.delivered < 1) return .pending;
                return .{ .ready = "> b = import \"demo/shop/books\"\n> export owed = b.closing + 1" };
            }
            if (std.mem.eql(u8, uri, "demo/shop/books.ki")) {
                if (self.delivered < 2) return .pending;
                return .{ .ready = "> d = import \"demo/shop/data\"\n> export closing = d.balance + 1" };
            }
            if (std.mem.eql(u8, uri, "demo/shop/data.ki")) {
                if (self.delivered < 3) return .pending;
                return .{ .ready = "> export balance = 40" };
            }
            return .{ .failed = .not_found };
        }
    };
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    var host: Host = .{};
    _ = workspace.setHost(.{ .context = &host, .read_url = Host.read, .mounted_roots = &.{"demo"} });
    defer _ = workspace.setHost(.{});

    const page = try workspace.repo.createFile("demo/shop/index.ki", 0o100644);
    try page.insert(0, "> s = import \"demo/shop/sales\"\n> s.owed + 1");
    const page_source = page.asConst();

    for (1..4) |level| {
        var artifact = try workspace.compileSource(&page_source);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), workspace.modules.pendingModulePaths().len);
        host.delivered = @intCast(level);
    }
    var artifact = try updateAndRun(&workspace, &page_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.pendingModulePaths().len);
    try std.testing.expectEqual(@as(?u64, 43), workspace.cellValue(artifact.cells.items[1].id));
}

test "a mounted module compiled before its own imports arrived recompiles once they do" {
    // The host fetches mounted content one import level at a time: the page's import arrives,
    // compiles, and only then asks for its own imports. The imported module must not keep the
    // interface it had while those were still on their way.
    const Host = struct {
        delivered: u8 = 0,

        fn read(raw: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!ReadUrlResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, uri, "demo/shop/books.ki")) {
                if (self.delivered < 1) return .pending;
                return .{ .ready = "> d = import \"demo/shop/data\"\n> export closing = d.balance + 1" };
            }
            if (std.mem.eql(u8, uri, "demo/shop/data.ki")) {
                if (self.delivered < 2) return .pending;
                return .{ .ready = "> export balance = 40" };
            }
            return .{ .failed = .not_found };
        }
    };
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    var host: Host = .{};
    _ = workspace.setHost(.{ .context = &host, .read_url = Host.read, .mounted_roots = &.{"demo"} });
    defer _ = workspace.setHost(.{});

    const page = try workspace.repo.createFile("demo/shop/forecast.ki", 0o100644);
    try page.insert(0, "> b = import \"demo/shop/books\"\n> b.closing + 1");
    const page_source = page.asConst();

    {
        var artifact = try workspace.compileSource(&page_source);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("demo/shop/books.ki", workspace.modules.pendingModulePaths()[0]);
    }
    host.delivered = 1;
    {
        var artifact = try workspace.compileSource(&page_source);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), workspace.modules.pendingModulePaths().len);
        try std.testing.expectEqualStrings("demo/shop/data.ki", workspace.modules.pendingModulePaths()[0]);
    }
    host.delivered = 2;
    var artifact = try updateAndRun(&workspace, &page_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.pendingModulePaths().len);
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(artifact.cells.items[1].id));
}

test "a module whose missing import is created recompiles with it" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> c = import \"c\"\n> export total = c.base + 1");
    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> b = import \"b\"\n> b.total + 1");
    const a_source = a.asConst();
    {
        var artifact = try updateAndRun(&workspace, &a_source);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expect(hasDiagnostic(&artifact, .external_definition_unavailable));
    }
    const changed_before = try workspace.modules.takeChangedModules(std.testing.allocator);
    std.testing.allocator.free(changed_before);

    const c = try workspace.repo.createFile("c.ki", 0o100644);
    try c.insert(0, "> export base = 40");
    // b named c while it was missing: c's arrival changes what b compiles to.
    const changed = try workspace.modules.takeChangedModules(std.testing.allocator);
    defer std.testing.allocator.free(changed);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqual(Workspace.ModuleChange{ .module = b.id, .source = false }, changed[0]);
    try workspace.recompileModule(b.id);

    var artifact = try updateAndRun(&workspace, &a_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(artifact.cells.items[1].id));
}

test "an import of a page whose content is withheld is one diagnostic" {
    const allocator = std.testing.allocator;
    var store = source_mod.MemStore.init(allocator);
    defer store.deinit();
    const records = try store.createFile("records.ki", 0o100644);
    try records.insert(0, "> export seats = 6");
    try store.setWithheld(records.id, true);
    const page = try store.createFile("index.ki", 0o100644);
    try page.insert(0, "> r = import \"records\"\n> r.seats + 1");

    var workspace = try Workspace.init(allocator, store.store());
    defer workspace.deinit();
    const page_source = page.asConst();
    var artifact = try workspace.compileSource(&page_source);
    defer artifact.deinit(allocator);
    try std.testing.expect(hasDiagnostic(&artifact, .import_denied));
    try std.testing.expect(!hasDiagnostic(&artifact, .unresolved_import));
}

test "files.list marks withheld files locked, and a folder locked only when everything in it is" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();
    const store = workspace.owned_repo.?;
    // Under a folder the working directory does not have: on a host with a file system, a
    // listing also bridges the working directory's own entries.
    for ([_][]const u8{ "w/secret.ki", "w/hidden/a.ki", "w/mixed/b.ki" }) |path| {
        const file = try store.createFile(path, 0o100644);
        try file.insert(0, "x");
        try store.setWithheld(file.id, true);
    }
    for ([_][]const u8{ "w/open.ki", "w/mixed/c.ki" }) |path| {
        const file = try store.createFile(path, 0o100644);
        try file.insert(0, "x");
    }
    const page = try store.createFile("index.ki", 0o100644);
    try page.insert(0,
        \\> root-locked = files.list "w" |> filter locked |> aggregate count
        \\> mixed-locked = files.list "w/mixed" |> filter locked |> aggregate count
    );
    const page_source = page.asConst();
    var artifact = try updateAndRun(&workspace, &page_source);
    defer artifact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    // In w/: secret.ki and hidden/ (all of it withheld); mixed/ holds c.ki the reader may read.
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[1].id));
}

test "std and the prelude stay out of the workspace repo and win over a stale copy" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    // A workspace file at `std/string.ki` must not shadow the built-in std module.
    const stale = try workspace.repo.createFile("std/string.ki", 0o100644);
    try stale.insert(0, "> export trim = fn x -> \"stale\"");
    const source = try addTestSource(&workspace, "> length [1 2 3]\n> s = import \"std/string\"\n> s.trim \" hi \"");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(artifact.cells.items[0].id));
    const trimmed = workspace.cellValue(artifact.cells.items[2].id).?;
    try std.testing.expectEqualStrings("hi", obj_mod.ptrFromInt(*obj_mod.StringObject, trimmed).asSlice());

    const infos = try workspace.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    for (infos) |info| {
        try std.testing.expect(!std.mem.eql(u8, info.path, "std/prelude.ki"));
    }
    try std.testing.expectEqual(@as(usize, 2), infos.len);
}

test "workspace reports unknown exports and unresolved imports" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = 1");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> x = import \"a\"\n> y = import \"zzz\"\n> x.nope");
    const b_source = b.asConst();

    var artifact = try workspace.compileSource(&b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(hasDiagnostic(&artifact, .unresolved_import));
    try std.testing.expect(hasDiagnostic(&artifact, .external_definition_unavailable));
}

test "a page importing a table that lost rows is told once" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("records.ki", 0o100644);
    try a.insert(0, "> export kids = |Name Age|\n     Ada 4\n     Bob\n     Cy 3");
    const b = try workspace.repo.createFile("page.ki", 0o100644);
    try b.insert(0, "> r = import \"records\"\n> r.kids |> aggregate count\n> r.kids |> select Name");
    const b_source = b.asConst();

    var artifact = try workspace.compileSource(&b_source);
    defer artifact.deinit(std.testing.allocator);

    var infos: usize = 0;
    for (artifact.check.?.diagnostics.items) |item| {
        if (item.code != .imports_partial_table) continue;
        try std.testing.expectEqual(diagnostic.Severity.info, item.severity);
        infos += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), infos);
    for (artifact.cells.items) |cell| try std.testing.expectEqual(cell_mod.CellStatus.ok, cell.status);
}

test "a page importing a table whose literal fails sees the failure, not a partial value" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // A comment inside the body is an error on the table (not a set-aside row), so the export
    // has no value. The importing page's cells that read it fail rather than compute on
    // nothing; the page is not told the table is partial, because it has no table at all.
    const a = try workspace.repo.createFile("records.ki", 0o100644);
    try a.insert(0, "> export kids = |Name Age|\n     Ada 4 // first\n     Bob 5");
    const b = try workspace.repo.createFile("page.ki", 0o100644);
    try b.insert(0, "> r = import \"records\"\n> r.kids |> aggregate count\n> 1 + 1");
    const b_source = b.asConst();

    var artifact = try workspace.compileSource(&b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(!hasDiagnostic(&artifact, .imports_partial_table));
    try std.testing.expect(artifact.cells.items[1].status != .ok);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[2].status);
}

test "workspace reports import cycles" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> x = import \"b\"\n> export va = 1 + 1");
    const a_source = a.asConst();
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> y = import \"a\"\n> export vb = 2 + 2");
    const b_source = b.asConst();

    var artifact_b = try workspace.update(&b_source);
    defer artifact_b.deinit(std.testing.allocator);

    var artifact_a = try workspace.update(&a_source);
    defer artifact_a.deinit(std.testing.allocator);
    try std.testing.expect(hasDiagnostic(&artifact_a, .import_cycle));
}

test "workspace removes vanished cells from the runtime" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, "> 1\n> 2");
    const source = file.asConst();

    var first = try updateAndRun(&workspace, &source);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), first.cells.items.len);
    const removed_id: bytecode.CellId = @bitCast(first.cells.items[1].id);
    try std.testing.expect(workspace.runtime.scheduler.contains(removed_id));

    try file.delete(3, 4);
    var second = try updateAndRun(&workspace, &source);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), second.cells.items.len);
    try std.testing.expect(!workspace.runtime.scheduler.contains(removed_id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(second.cells.items[0].id));
}

test "completions distinguish prose bodies from embedded expressions" {
    const cases = [_]struct { text: []const u8, expect_code: bool = false }{
        .{ .text = "> ui.callout ~\n  f" },
        .{ .text = "> ui.callout ~ f" },
        .{ .text = "> ui.callout ~\n  first\n  f" },
        .{ .text = "> ui.callout ~\n  - f" },
        .{ .text = "> ui.bold ~\n  f" },
        .{ .text = "> ui.callout ~\n  \\(ui.bold ~ f)" },
        .{ .text = "> ui.callout ~\n  \\(f)", .expect_code = true },
        .{ .text = "> ui.callout ~\n  \\(f", .expect_code = true },
        .{ .text = "> f", .expect_code = true },
    };
    for (cases) |case| {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const source = try addTestSource(&workspace, case.text);
        var artifact = try workspace.compileSource(&source);
        defer artifact.deinit(std.testing.allocator);
        var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
        defer idx.deinit();
        const offset = std.mem.findLast(u8, case.text, "f").?;
        const cursor = (try source.posToAtom(@intCast(offset))).?;
        const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "f");
        defer ide.freeCompletions(std.testing.allocator, items);
        if (case.expect_code) {
            var found_filter = false;
            for (items) |item| found_filter = found_filter or std.mem.eql(u8, item.name, "filter");
            try std.testing.expect(found_filter);
        } else try std.testing.expectEqual(@as(usize, 0), items.len);
    }
}

test "an import's interface survives std modules loading later in the same compile" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export hi = 1 + 1\n> export people = |Name Age| Ann 30 Bob 20");
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0,
        \\> x = import "a"
        \\> string.trim " a "
        \\> math.abs (0 - 5)
        \\> list.sum [1 2]
        \\> option.default (:int? null) 0
        \\> date.year 2025-06-18
        \\> time.hour 10:00:00
        \\> path.basename "a/b.ki"
        \\> x.people |> select Name Age = (Age |> format.percent 1)
        \\> x.hi + (x.people |> aggregate count)
    );
    const b_source = b.asConst();
    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(artifact.cells.items[9].id));
}

test "an export whose body can only trap links to its slot instead of re-running in the importer" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // `name` takes a string, so passing the optional `Note` may raise !null. That trap does not
    // make `named` depend on who reads it: the importer links to a's slot. As a thunk it would
    // re-run in b, which does not import c ("external definition not linked").
    const c = try workspace.repo.createFile("c.ki", 0o100644);
    try c.insert(0, "> export rows = |Note| x y _ |> filter Note == \"x\" or Note == \"y\"");
    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0,
        \\> q = import "c"
        \\> rows = q.rows
        \\> name = fn :string s -> s
        \\> export named = rows |> select N = (name Note)
    );
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0,
        \\> x = import "a"
        \\> length x.named
    );
    const b_source = b.asConst();
    var artifact = try updateAndRun(&workspace, &b_source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(artifact.cells.items[1].id));
}

test "a group field split around a call keeps its table while the tree grows" {
    // Rebuilding `string.contains S "y"` under the format grows the core tree's extra list
    // while splitting the group field around the call.
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> pct = format.percent 0
        \\> t = |M S| a x a y b z
        \\> t |> group M Share = (pct (count (string.contains S "y") / count))
        \\
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
}

test "filesUsed: a page, the modules it imports, and the files they read" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();
    const files = [_][2][]const u8{
        .{ "shop/records.ki", "> export staff = |Name Rate| Ana 22 Ben 17\n" },
        .{ "shop/data/a.csv", "Item,Qty\nTea,2\n" },
        .{ "shop/data/b.csv", "Item,Qty\nCake,1\n" },
        .{ "shop/data/notes.txt", "listed, never read\n" },
        .{ "shop/other.ki", "> x = 1\n" },
        .{
            "shop/feed.ki",
            \\> listed = files.list "./data/" |> filter string.ends-with name ".csv" |> sort name
            \\> loaded = listed |> extend Rows = (:|Item = string Qty = int| read-table path)
            \\> export sales = list.concat (loaded |> map Rows)
            \\
        },
        .{
            "shop/page.ki",
            \\> records = import "./records"
            \\> feed = import "./feed"
            \\> length records.staff + length feed.sales
            \\
        },
    };
    var page: ?source_mod.Source = null;
    for (files) |entry| {
        const file = try workspace.repo.createFile(entry[0], 0o100644);
        try file.insert(0, entry[1]);
        if (std.mem.eql(u8, entry[0], "shop/page.ki")) page = file.asConst();
    }
    var artifact = try updateAndRun(&workspace, &page.?);
    defer artifact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const used = try workspace.filesUsed(allocator, artifact.module);
    defer {
        for (used) |path| allocator.free(path);
        allocator.free(used);
    }
    try std.testing.expectEqualStrings("shop/page.ki", used[0]);
    std.mem.sort([]u8, used[1..], {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const expected = [_][]const u8{ "shop/data/a.csv", "shop/data/b.csv", "shop/feed.ki", "shop/records.ki" };
    try std.testing.expectEqual(expected.len, used.len - 1);
    for (expected, used[1..]) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "page memory cap turns native and batch allocation exhaustion into recoverable cell failures" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    // Seed the input tables first, then tighten the page budget so small expressions (`ok`,
    // `small`) still fit while `range`, `repeat`, `__chart`, and batched `repeat` each run out of
    // memory inside their own native call.
    const file = try workspace.repo.createFile("oom.ki", 0o100644);
    try file.insert(0,
        \\> rows = table.of (list.scan (range 1 300) (fn _ i -> {Name = "category-label-text" Value = i * 2}) {Name = "category-label-text" Value = 0})
        \\> seeds = table.of (list.scan (range 1 100) (fn _ i -> {S = "0123456789abcdef"}) {S = "0123456789abcdef"})
        \\
    );
    const src = file.asConst();
    var setup = try updateAndRun(&workspace, &src);
    const committed_setup = workspace.runtime.scheduler.page_memory.get(setup.module).?.committed_used;
    setup.deinit(allocator);

    workspace.runtime.scheduler.setPageMemoryLimit(committed_setup + 32 * 1024);
    try file.insert(try file.len(),
        \\> ok = 1 + 2
        \\> big-range = range 0 10000
        \\> big-str = string.repeat "abcdefghij" 10000
        \\> small = |X Y| 1 2 3 4
        \\> big-chart = rows |> chart.bar x = Name y = Value
        \\> batched = seeds |> extend Big = (string.repeat S 100)
        \\
    );
    var artifact = try updateAndRun(&workspace, &src);
    defer artifact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    // `rows`, `seeds`, `ok`, and `small` stay fresh while the memory-exceeding cells fail cleanly.
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[0].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[1].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[2].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.failed, workspace.cellView(artifact.cells.items[3].id).?.state);
    try std.testing.expectEqualStrings("range: out of memory", workspace.runtime.scheduler.cellFailure(@bitCast(artifact.cells.items[3].id)).?.description());
    try std.testing.expectEqual(scheduler_mod.CellView.State.failed, workspace.cellView(artifact.cells.items[4].id).?.state);
    try std.testing.expectEqualStrings("repeat: out of memory", workspace.runtime.scheduler.cellFailure(@bitCast(artifact.cells.items[4].id)).?.description());
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[5].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.failed, workspace.cellView(artifact.cells.items[6].id).?.state);
    try std.testing.expectEqualStrings("__chart: out of memory", workspace.runtime.scheduler.cellFailure(@bitCast(artifact.cells.items[6].id)).?.description());
    try std.testing.expectEqual(scheduler_mod.CellView.State.failed, workspace.cellView(artifact.cells.items[7].id).?.state);

    // Editing the page to fit within the cap recovers cleanly on the very next compile/run.
    const old_len = try file.len();
    try file.delete(0, @intCast(old_len));
    try file.insert(0,
        \\> ok = 1 + 2
        \\> small-range = range 0 10
        \\> length small-range => 10
        \\
    );
    var recovered = try updateAndRun(&workspace, &src);
    defer recovered.deinit(allocator);
    for (recovered.cells.items) |cell| {
        if (workspace.cellView(cell.id)) |view| {
            try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, view.state);
        }
    }
}

test "page memory cap counts committed durable values across cells of the same page" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    // Each `range 0 30000` allocates one ~240 KiB flat i64 vector (~360 KiB arena chunk) and
    // commits ~240 KiB durable; under a 768 KiB page budget, the first two cells commit (~480 KiB
    // durable) and the third exceeds the remaining page budget.
    workspace.runtime.scheduler.setPageMemoryLimit(768 * 1024);

    const file = try workspace.repo.createFile("multi.ki", 0o100644);
    try file.insert(0,
        \\> a = range 0 30000
        \\> b = range (length a) (length a + 30000)
        \\> c = range (length b) (length b + 30000)
        \\
    );
    const src = file.asConst();
    var artifact = try updateAndRun(&workspace, &src);
    defer artifact.deinit(allocator);

    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[0].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(artifact.cells.items[1].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.failed, workspace.cellView(artifact.cells.items[2].id).?.state);
    try std.testing.expectEqualStrings("range: out of memory", workspace.runtime.scheduler.cellFailure(@bitCast(artifact.cells.items[2].id)).?.description());

    // Deleting `a` frees its committed slot bytes so two 240 KiB cells fit and succeed on recompile.
    const old_len = try file.len();
    try file.delete(0, @intCast(old_len));
    try file.insert(0,
        \\> b = range 0 30000
        \\> c = range (length b) (length b + 30000)
        \\
    );
    var shrunk = try updateAndRun(&workspace, &src);
    defer shrunk.deinit(allocator);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(shrunk.cells.items[0].id).?.state);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, workspace.cellView(shrunk.cells.items[1].id).?.state);
}

fn addDiagnosticTestSource(workspace: *Workspace, text: []const u8) !source_mod.Source {
    const file = try workspace.repo.createFile("test.ki", 0o100644);
    try file.insert(0, text);
    return file.asConst();
}

test "diagnostic locations resolve atoms to token ranges" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addDiagnosticTestSource(&workspace, "> 1 + 2.0");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const location: diagnostic.Location = .{ .module = source.id, .atom = (try source.posToAtom(4)).? };
    const range = (try diagnostic.resolveRange(location, &source, &artifact.parse.tree)).?;
    try std.testing.expectEqual(@as(u32, 4), range.start);
    try std.testing.expectEqual(@as(u32, 5), range.end);

    const wide: diagnostic.Location = .{ .module = source.id, .atom = (try source.posToAtom(6)).? };
    const wide_range = (try diagnostic.resolveRange(wide, &source, &artifact.parse.tree)).?;
    try std.testing.expectEqual(@as(u32, 6), wide_range.start);
    try std.testing.expectEqual(@as(u32, 9), wide_range.end);

    const point: diagnostic.Location = .{ .module = source.id, .atom = (try source.posToAtom(4)).?, .point = true };
    const point_range = (try diagnostic.resolveRange(point, &source, &artifact.parse.tree)).?;
    try std.testing.expectEqual(@as(u32, 4), point_range.start);
    try std.testing.expectEqual(@as(u32, 4), point_range.end);
}

test "artifact diagnostics include every stage diagnostics" {
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{ .std_load_policy = .none });
    defer workspace.deinit();

    const source = try addDiagnosticTestSource(&workspace, "> 1");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const compiled_source = &source;
    const location: diagnostic.Location = .{ .module = artifact.module, .atom = (try source.posToAtom(2)).? };
    try artifact.desugar.?.diagnostics.append(std.testing.allocator, .{
        .stage = .desugar,
        .severity = .@"error",
        .owner = .{ .module = artifact.module },
        .code = .eval_trap,
        .location = location,
    });
    try artifact.emit.?.diagnostics.append(std.testing.allocator, .{
        .stage = .emit,
        .severity = .@"error",
        .owner = .{ .module = artifact.module },
        .code = .eval_trap,
        .location = location,
    });

    var buf: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = artifact.stageDiagnostics();
    lists[5] = &.{};
    try diagnostic.formatDiagnosticLists(&lists, workspace.diagnosticContext(), compiled_source, &artifact.parse.tree, &writer);
    const actual = writer.buffered();

    try std.testing.expect(std.mem.find(u8, actual, "desugar:eval_trap module=1 @2..3 error evaluation trap") != null);
    try std.testing.expect(std.mem.find(u8, actual, "emit:eval_trap module=1 @2..3 error evaluation trap") != null);
}

test "cli diagnostics format 1-based line and column" {
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{ .std_load_policy = .none });
    defer workspace.deinit();

    const source = try addDiagnosticTestSource(&workspace, "Intro\n> 1 + \"a\"\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const check_diags = artifact.check.?.diagnostics.items;
    try std.testing.expect(check_diags.len > 0);

    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try diagnostic.formatCliDiagnostic("sample.ki", check_diags[0], workspace.diagnosticContext(), &source, &artifact.parse.tree, &writer);
    const actual = writer.buffered();

    try std.testing.expect(std.mem.startsWith(u8, actual, "sample.ki:2:"));
    try std.testing.expect(std.mem.find(u8, actual, ": error: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, actual, "\n"));
}

test "same nominal type name in two modules stays distinct without colliding" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const mod_a = try workspace.repo.createFile("a.ki", 0o100644);
    try mod_a.insert(0, "> export User = :{id = int}\n> export mk = fn :int x -> :User {id = x}");
    const mod_b = try workspace.repo.createFile("b.ki", 0o100644);
    try mod_b.insert(0, "> export User = :{name = string}\n> export mk = fn :string s -> :User {name = s}");
    const main_file = try workspace.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, "> a = import \"a\"\n> b = import \"b\"\n> u1 = a.mk 7\n> u2 = b.mk \"ada\"\n> u1.id\n> u2.name");
    const main_source = main_file.asConst();

    var artifact = try updateAndRun(&workspace, &main_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 7), workspace.cellValue(artifact.cells.items[4].id));
    try std.testing.expect(workspace.cellValue(artifact.cells.items[5].id) != null);
}

test "ensureInterface detects direct repo edits to an imported module without polling takeChangedModules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const lib_file = try workspace.repo.createFile("lib.ki", 0o100644);
    try lib_file.insert(0, "> export x = 10");
    const app_file = try workspace.repo.createFile("app.ki", 0o100644);
    try app_file.insert(0, "> lib = import \"lib\"\n> lib.x");
    const app_source = app_file.asConst();

    var a1 = try updateAndRun(&workspace, &app_source);
    defer a1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 10), workspace.cellValue(a1.cells.items[1].id));

    // Edit lib.ki directly in repo without calling takeChangedModules, then recompile app.ki.
    try lib_file.delete(0, "> export x = 10".len);
    try lib_file.insert(0, "> export x = 42");
    var a2 = try updateAndRun(&workspace, &app_source);
    defer a2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(a2.cells.items[1].id));
}

test "workspace unregisters removed state params and recycles removed cell slots" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const page = try workspace.repo.createFile("page.ki", 0o100644);
    try page.insert(0, "> p = state 1\n> a = [1 2]\n> p");
    const src = page.asConst();

    var a1 = try updateAndRun(&workspace, &src);
    defer a1.deinit(std.testing.allocator);
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try workspace.setParamOverrideText(a1.module, "p", "5"));

    // Delete `p` and `a` and replace with `b`: `p` unregisters and old slots enter the free pool.
    try page.delete(0, "> p = state 1\n> a = [1 2]\n> p".len);
    try page.insert(0, "> b = [3 4]\n> b");
    var a2 = try updateAndRun(&workspace, &src);
    defer a2.deinit(std.testing.allocator);
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.unknown, try workspace.setParamOverrideText(a2.module, "p", "9"));

    // Subsequent edits reuse the reclaimed slots instead of advancing `next_slot` unboundedly.
    const next_slot_after_reclaim = workspace.runtime.linkage.next_slot;
    try page.delete(0, "> b = [3 4]\n> b".len);
    try page.insert(0, "> c = [5 6]\n> c");
    var a3 = try updateAndRun(&workspace, &src);
    defer a3.deinit(std.testing.allocator);
    try std.testing.expectEqual(next_slot_after_reclaim, workspace.runtime.linkage.next_slot);
}

test "nominal type edits publish new immutable handles without mutating live artifacts" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    const file = try workspace.repo.createFile("nom.ki", 0o100644);
    try file.insert(0, "> box = :(type a -> {v = a})\n> x = :(box int) {v = 1}\n> x\n");
    const src = file.asConst();

    var a1 = try updateAndRun(&workspace, &src);
    defer a1.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), a1.check.?.diagnostics.items.len);
    const old_ty = a1.cells.items[2].ty;
    const old_nid = workspace.types.get(old_ty).named_app.nominal;
    const old_body = workspace.types.get(old_ty).named_app.body;
    try std.testing.expect(old_body != .none);

    // Unrelated edit leaves `box` unchanged: must reuse the exact same NominalId.
    try file.insert(try file.len(), "> y = 2\n");
    var a2 = try updateAndRun(&workspace, &src);
    defer a2.deinit(allocator);
    try std.testing.expectEqual(old_nid, workspace.types.get(a2.cells.items[2].ty).named_app.nominal);

    // Changing `box`'s body must publish a fresh NominalId and leave `old_nid` + `old_ty` untouched.
    try file.delete(0, try file.len());
    try file.insert(0, "> box = :(type a -> {v = a label = string})\n> x = :(box int) {v = 1 label = \"hi\"}\n> x\n");
    var a3 = try updateAndRun(&workspace, &src);
    defer a3.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), a3.check.?.diagnostics.items.len);
    const new_ty = a3.cells.items[2].ty;
    const new_nid = workspace.types.get(new_ty).named_app.nominal;
    try std.testing.expect(new_nid != old_nid);
    try std.testing.expectEqual(old_body, workspace.types.get(old_ty).named_app.body);
    try std.testing.expectEqual(@as(usize, 1), workspace.types.get(old_body).record.fields.len);
    try std.testing.expectEqual(@as(usize, 2), workspace.types.get(workspace.types.get(new_ty).named_app.body).record.fields.len);

    // A broken cyclic edit must not wipe `new_nid`'s body.
    const new_body_before = workspace.types.nominalBody(new_nid);
    try file.delete(0, try file.len());
    try file.insert(0, "> box = :box\n");
    var a4 = try updateAndRun(&workspace, &src);
    defer a4.deinit(allocator);
    try std.testing.expect(a4.check.?.diagnostics.items.len > 0);
    try std.testing.expectEqual(new_body_before, workspace.types.nominalBody(new_nid));
}

test "ParsedPage reuses cached syntax tree across edits to unrelated files" {
    const table_plan = @import("../workspace/table_plan.zig");
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    const file_a = try workspace.repo.createFile("a.ki", 0o100644);
    try file_a.insert(0, "> x = 1\n");
    const file_b = try workspace.repo.createFile("b.ki", 0o100644);
    try file_b.insert(0, "> y = 2\n");
    const src_a = file_a.asConst();

    var art_a = try updateAndRun(&workspace, &src_a);
    defer art_a.deinit(allocator);

    // Edit unrelated file B: repo changeSeq advances, yet ParsedPage for A must still borrow art_a's tree.
    try file_b.insert(try file_b.len(), "> z = 3\n");
    var page1 = try table_plan.ParsedPage.openSource(allocator, src_a, &art_a);
    defer page1.deinit();
    try std.testing.expect(page1.borrowed_tree != null);

    // Editing file A itself invalidates the cache and triggers a fresh parse.
    try file_a.insert(try file_a.len(), "> w = 4\n");
    var page2 = try table_plan.ParsedPage.openSource(allocator, src_a, &art_a);
    defer page2.deinit();
    try std.testing.expect(page2.borrowed_tree == null);
}

test "workspace releases transient core and SSA IRs unless record_passes is enabled" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    const src = try addTestSource(&workspace, "> x = 1 + 2\n> x * 3");
    var prod = try updateAndRun(&workspace, &src);
    defer prod.deinit(allocator);

    try std.testing.expectEqual(@as(?u64, 9), workspace.cellValue(prod.cells.items[1].id));
    try std.testing.expectEqual(@as(usize, 0), prod.desugar.?.tree.nodes.items.len);
    try std.testing.expectEqual(@as(usize, 0), prod.lower.?.program.functions.items.len);
    try std.testing.expectEqual(@as(usize, 0), prod.relational.?.program.functions.items.len);
    try std.testing.expect(prod.check.?.tree.nodes.items.len > 1);

    workspace.record_passes = true;
    var debug_art = try updateAndRun(&workspace, &src);
    defer debug_art.deinit(allocator);
    try std.testing.expect(debug_art.desugar.?.tree.nodes.items.len > 1);
    try std.testing.expect(debug_art.lower.?.program.functions.items.len > 0);
    try std.testing.expect(debug_art.relational.?.program.functions.items.len > 0);
}

test "ModuleState template_tree compacts to reachable generic template subtrees" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    var lib_src: std.ArrayList(u8) = .empty;
    defer lib_src.deinit(allocator);
    try lib_src.appendSlice(allocator,
        \\> helper = fn x -> x
        \\> export wrap = fn x -> helper x
        \\
    );
    // Add many unrelated non-template cells and prose blocks that should not be retained in template_tree.
    for (0..40) |i| {
        try lib_src.print(allocator, "Unrelated prose paragraph {d}.\n\n> unused_{d} = {d} + {d}\n\n", .{ i, i, i, i + 1 });
    }

    const lib_file = try workspace.repo.createFile("lib.ki", 0o100644);
    try lib_file.insert(0, lib_src.items);
    const lib = lib_file.asConst();
    var lib_art = try updateAndRun(&workspace, &lib);
    defer lib_art.deinit(allocator);

    const state = workspace.modules.modules.get(lib.id).?;
    const tmpl_tree = state.template_tree.?;
    try std.testing.expect(tmpl_tree.nodes.items.len < lib_art.check.?.tree.nodes.items.len / 4);

    // Cross-module instantiation against the compacted template tree must compile and run.
    const app_file = try workspace.repo.createFile("app.ki", 0o100644);
    try app_file.insert(0,
        \\> lib = import "lib"
        \\> lib.wrap 42
        \\> lib.wrap "hi"
    );
    const app = app_file.asConst();
    var app_art = try updateAndRun(&workspace, &app);
    defer app_art.deinit(allocator);

    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(app_art.cells.items[1].id));
    const hi_bits = workspace.cellValue(app_art.cells.items[2].id).?;
    try std.testing.expectEqualStrings("hi", obj_mod.ptrFromInt(*obj_mod.StringObject, hi_bits).asSlice());
}

test "workspace evicts unreachable and deleted modules and reclaims their cells and slots" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    const helper_file = try workspace.repo.createFile("helper.ki", 0o100644);
    try helper_file.insert(0, "> export base = 10\n");
    const app_file = try workspace.repo.createFile("app.ki", 0o100644);
    try app_file.insert(0, "> helper = import \"helper\"\n> helper.base + 5\n");
    const scratch_file = try workspace.repo.createFile("scratch.ki", 0o100644);
    try scratch_file.insert(0, "Scratch doc.\n\n> export temp = state 7\n> temp + 1\n");

    const app = app_file.asConst();
    const scratch = scratch_file.asConst();

    var app_art = try updateAndRun(&workspace, &app);
    defer app_art.deinit(allocator);
    var scratch_art = try updateAndRun(&workspace, &scratch);
    defer scratch_art.deinit(allocator);

    try std.testing.expectEqual(@as(?u64, 15), workspace.cellValue(app_art.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 8), workspace.cellValue(scratch_art.cells.items[1].id));
    try std.testing.expect(workspace.modules.modules.contains(scratch.id));
    const slots_before = workspace.runtime.linkage.slots.count();

    // Evicting everything unreachable from `app` removes `scratch` while keeping `app` and `helper`.
    const evicted = try workspace.evictUnreachableModules(&.{app.id});
    try std.testing.expectEqual(@as(usize, 1), evicted);
    try std.testing.expect(!workspace.modules.modules.contains(scratch.id));
    try std.testing.expect(workspace.modules.modules.contains(app.id));
    try std.testing.expect(workspace.modules.modules.contains(helper_file.id));
    try std.testing.expectEqual(@as(?u64, null), workspace.cellValue(scratch_art.cells.items[1].id));
    try std.testing.expect(workspace.runtime.linkage.slots.count() < slots_before);
    try std.testing.expectEqual(@as(?u64, 15), workspace.cellValue(app_art.cells.items[1].id));

    // Deleting `helper.ki` surfaces `deleted = true` in `takeChangedModules`; evicting marks `app` stale.
    const initial_changes = try workspace.modules.takeChangedModules(allocator);
    allocator.free(initial_changes);
    try workspace.repo.deleteFile(helper_file.id);
    const del_changes = try workspace.modules.takeChangedModules(allocator);
    defer allocator.free(del_changes);
    try std.testing.expectEqual(@as(usize, 1), del_changes.len);
    try std.testing.expectEqual(helper_file.id, del_changes[0].module);
    try std.testing.expect(del_changes[0].deleted);

    try std.testing.expect(try workspace.evictModule(helper_file.id));
    const stale = try workspace.modules.staleModules(allocator);
    defer allocator.free(stale);
    try std.testing.expectEqualSlices(u32, &.{app.id}, stale);
}
