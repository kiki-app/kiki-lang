//! Tests for relational lowering, SSA optimization, and column presentation.

const std = @import("std");
const table_view = @import("../runtime/table_view.zig");
const table_text = @import("../render/table_text.zig");
const render = @import("../render/render.zig");
const output_mod = @import("../render/output.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const optimize = @import("../compiler/optimize.zig");
const ssa = @import("../ir/ssa.zig");
const ssa_format = @import("../ir/ssa_format.zig");
const debug_ir = @import("../ir/debug.zig");
const format = @import("../compiler/format.zig");
const obj_mod = @import("../runtime/object.zig");

// select (pure picks) lowers to the column dialect (the physical plan): the rel chain becomes
// a get per picked column, assembled by make_table_cols, with no rel.* left.
test "select lowers to make_table_cols" {
    try expectSsaContains(
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> people |> select Name Age
    , &.{"make_table_cols"});
    try expectSsaLacks(
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> people |> select Name Age
    , "exec_plan");
}

// Computed columns lower to `col_apply` over logical Columns and execute via `evalBatch`.
test "computed select lowers to col_apply" {
    try expectSsaContains(
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> people |> select Doubled = Age + Age
    , &.{ "col_apply", "make_table_cols" });
}

// Passing the implicit table row to a statically-known helper does not force row materialization:
// inline substitutes the row argument, leaving field gets for the column synthesizer to batch.
test "whole-row helper in select inlines to col_apply" {
    const source =
        \\> total = fn r -> r.a + r.b
        \\> pairs = |a b| 3 4 1 2
        \\> pairs |> select a b c = (total $)
    ;
    try expectSsaContains(source, &.{ "col_apply", "make_table_cols" });
    try expectSsaLacks(source, "table_apply");
    try expectSsaLacks(source, "exec_plan");
}

// A helper that cannot inline may still consume the whole row through the scalar table_apply
// floor for that column alone, without forcing table_from_records across the whole projection.
test "whole-row helper falls back to table_apply" {
    const source =
        \\> choose = fn r -> if r.a > 1 -> r.a * choose {a = r.a - 1 b = r.b} else -> r.b
        \\> pairs = |a b| 3 4 1 2
        \\> pairs |> select c = (choose $)
    ;
    try expectSsaContains(source, &.{ "table_apply", "make_table_cols" });
    try expectSsaLacks(source, "table_from_records");
    try expectSsaLacks(source, "exec_plan");
}

// A helper ending in a conditional splices into the row closure and if-converts, so the field
// batches like an inline conditional would.
test "whole-row helper with a conditional inlines into the projection" {
    const source =
        \\> choose = fn r -> if r.a > 1 -> r.a + r.b else -> r.b
        \\> pairs = |a b| 3 4 1 2
        \\> pairs |> select c = (choose $)
    ;
    try expectSsaLacks(source, "table_apply");
    try expectSsaLacks(source, "exec_plan");
}

// table.of splits an in-memory record list straight into a table: the checker front door
// lowers to the same table_from_records op the whole-row projection fallback uses.
test "table.of lowers to table_from_records" {
    try expectSsaContains(
        \\> table.of [{Name = "Alice" Age = 30}]
    , &.{"table_from_records"});
}

// filter + select lowers fully: the predicate batches through col_apply into a mask column, the
// picked Name column is compacted by it (col_compact), and nothing relational survives.
test "filter+select lowers to col_apply + col_compact" {
    try expectSsaContains(
        \\> people = |Name Age City| "Alice" 30 "NY"
        \\> people |> filter Age > 18 |> select Name
    , &.{ "col_apply", "col_compact", "make_table_cols" });
    try expectSsaLacks(
        \\> people = |Name Age City| "Alice" 30 "NY"
        \\> people |> filter Age > 18 |> select Name
    , "exec_plan");
}

// aggregate lowers to a whole-column reduce: the value column folds to a scalar (col_reduce),
// with no relational op left and no make_table (the result is scalar).
test "aggregate scalar lowers to col_reduce" {
    try expectSsaContains(
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> people |> aggregate sum Age
    , &.{"col_reduce"});
    try expectSsaLacks(
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> people |> aggregate sum Age
    , "exec_plan");
}

// group lowers to the fused sort/segment/reduce kernel: an order permutation, a segment op, and a
// per-group reduce: no relational op survives and the inner nest is never materialized.
test "group fused-reduce lowers to col_segment + col_reduce_seg" {
    try expectSsaContains(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept total = (sum Age)
    , &.{ "col_order", "col_segment", "col_reduce_seg", "make_table_cols" });
    try expectSsaLacks(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept total = (sum Age)
    , "exec_plan");
}

// A keys-only group materializes the non-key columns into a nested inner column: the chain
// sorts/segments, then col_nest builds a sub-table per group. No relational op survives.
test "keys-only group lowers to col_nest" {
    try expectSsaContains(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept
    , &.{ "col_segment", "col_nest", "make_table_cols" });
    try expectSsaLacks(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept
    , "exec_plan");
}

// flatten is a direct table op (no kernel chain): it consumes the nested table value and emits a
// flatten op that becomes a flatten-table instruction; the nested group still lowers to col_nest.
test "group then flatten lowers to flatten op" {
    try expectSsaContains(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept |> flatten
    , &.{ "col_nest", "flatten" });
}

// embed lowers onto the shared kernel substrate: col_order + col_gather sort t2 by the join
// key, then col_nest_join binary-search-probes each t1 key's run: no bespoke nested-loop op left.
test "embed lowers to the sort + nest-join substrate" {
    try expectSsaContains(
        \\> a = |K V| "x" 1
        \\> b = |K W| "x" 2
        \\> a |> embed b K
    , &.{ "col_order", "col_gather", "col_nest_join", "make_table_cols" });
    try expectSsaLacks(
        \\> a = |K V| "x" 1
        \\> b = |K W| "x" 2
        \\> a |> embed b K
    , "exec_plan");
}

// Nested queries over an embedded/grouped sub-table lower bottom-up: inner `rel_*` pipelines
// lower to ordinary `col_*` kernels inside the row closure before the outer `col_apply` wraps
// it, so arbitrary nested queries execute uniformly with no surviving `rel_*` ops.
test "nested aggregate lowers bottom-up via col_apply" {
    try expectSsaContains(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Headcount = (aggregate inner count) Total = (inner |> aggregate sum Age)
    , &.{ "col_nest_join", "col_apply", "col_reduce", "make_table_cols" });
    try expectSsaLacks(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Headcount = (aggregate inner count) Total = (inner |> aggregate sum Age)
    , "exec_plan");
}

test "nested filtered aggregate lowers bottom-up via col_apply" {
    try expectSsaContains(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Adult = (inner |> filter Age > 15 |> aggregate count) Total = (inner |> filter Age > 15 |> aggregate sum Age)
    , &.{ "col_nest_join", "col_apply", "col_compact", "col_reduce", "make_table_cols" });
    try expectSsaLacks(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Adult = (inner |> filter Age > 15 |> aggregate count) Total = (inner |> filter Age > 15 |> aggregate sum Age)
    , "exec_plan");
}

test "nested table filter and sort lower bottom-up via col_apply" {
    try expectSsaContains(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Adults = (inner |> filter Age > 15 |> sort -Age)
    , &.{ "col_nest_join", "col_apply", "col_compact", "col_order", "make_table_cols" });
    try expectSsaLacks(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age| Eng X 10 Eng Y 20 Sales Z 30 Sales W 40
        \\> depts |> embed emps Dept |> select Dept Adults = (inner |> filter Age > 15 |> sort -Age)
    , "exec_plan");
}

test "nested table select lowers bottom-up via col_apply" {
    try expectSsaContains(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age Active| Eng X 10 true Eng Y 20 false Sales Z 30 true Sales W 40 true
        \\> depts |> embed emps Dept |> select Dept Names = (inner |> select Name Double = (Age * 2)) Facts = (inner |> select Name Active)
    , &.{ "col_nest_join", "col_apply", "make_table_cols" });
    try expectSsaLacks(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> emps = |Dept Name Age Active| Eng X 10 true Eng Y 20 false Sales Z 30 true Sales W 40 true
        \\> depts |> embed emps Dept |> select Dept Names = (inner |> select Name Double = (Age * 2)) Facts = (inner |> select Name Active)
    , "exec_plan");
}

// A nested table literal: a column annotated with its sub-table type, cells ( ... ) of flat rows.
// Each nested sub-table const-folds (const_table); the parent assembles them with make_table.
test "nested table literal const-folds the sub-table" {
    try expectSsaContains(
        \\> g = |:string Dept :|Name Age| inner| "Eng" ("Alice" 30 "Bob" 25)
    , &.{ "const_table", "make_table" });
}

// optimize lowering invariants, asserted structurally (values are covered by the suites above,
// which all run through the optimized program). Compiling redundant code and the pass must: shrink
// it, drop every reduced op tag it targets, and be idempotent: a second run is a no-op (the
// fixpoint converged).
test "optimize cleans up a group query" {
    // The non-key column gathered but never projected drops (DCE); the key gathered for both the
    // segment and the output collapses to one (CSE).
    try expectOptimized(
        \\> staff = |Dept Name Age| "Eng" "Alice" 30 "Sales" "Bob" 25
        \\> staff |> group Dept total = (sum Age)
    , &.{.col_gather});
}

test "optimize CSEs common subexpressions in plain code" {
    // Generality: the pass reads only refLayout, so a plain expression with a repeated subterm
    // folds the duplicate: no query, no column dialect involved.
    try expectOptimized(
        \\> f = fn x -> (x + x) * (x + x)
        \\> f 5
    , &.{.add});
}

fn opCount(program: *const ssa.Program) usize {
    var count: usize = 0;
    for (program.functions.items) |*function| count += function.codes.items.len;
    return count;
}

fn tagCount(program: *const ssa.Program, tag: ssa.OpTag) usize {
    var count: usize = 0;
    for (program.functions.items) |*function| {
        for (function.codes.items) |op| if (op.tag == tag) {
            count += 1;
        };
    }
    return count;
}

fn expectOptimized(source: []const u8, reduced: []const ssa.OpTag) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var ws = try workspace_mod.Workspace.initOwned(gpa);
    defer ws.deinit();
    ws.record_passes = true;
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(gpa);

    const kernel = artifact.relational.?.at("kernel").?;
    const optimized = artifact.relational.?.at("optimize").?;
    try std.testing.expect(opCount(optimized) < opCount(kernel));
    for (reduced) |tag| try std.testing.expect(tagCount(optimized, tag) < tagCount(kernel, tag));

    var again = try optimized.clone(gpa);
    defer again.deinit();
    try optimize.run(&again);
    try std.testing.expectEqual(opCount(optimized), opCount(&again));
}

fn expectSsaLacks(source: []const u8, needle: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var ws = try workspace_mod.Workspace.initOwned(gpa);
    defer ws.deinit();
    ws.record_passes = true;
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    var ctx: debug_ir.Context = .{ .source = source, .symbols = &ws.symbols, .types = &ws.types };
    defer ctx.deinit(gpa);
    try ssa_format.format(artifact.relational.?.at("kernel").?, &ctx, &out.writer);
    if (std.mem.find(u8, out.written(), needle) != null) {
        std.debug.print("\nSSA unexpectedly contains '{s}':\n{s}\n", .{ needle, out.written() });
        return error.SsaMismatch;
    }
}

fn expectSsaContains(source: []const u8, needles: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var ws = try workspace_mod.Workspace.initOwned(gpa);
    defer ws.deinit();
    ws.record_passes = true;
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    var ctx: debug_ir.Context = .{ .source = source, .symbols = &ws.symbols, .types = &ws.types };
    defer ctx.deinit(gpa);
    try ssa_format.format(artifact.relational.?.at("kernel").?, &ctx, &out.writer);
    const text = out.written();
    for (needles) |needle| {
        if (std.mem.find(u8, text, needle) == null) {
            std.debug.print("\nSSA missing '{s}':\n{s}\n", .{ needle, text });
            return error.SsaMismatch;
        }
    }
}

test "view faces carry their face and plot column at runtime" {
    const source =
        \\> s = choice ["A" "B"]
        \\> t = |Name (Stage |> s) Due| X A 2026-08-12 Y B 2026-08-21
        \\> b = t |> view.board Stage
        \\> c = t |> view.calendar Due
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("board.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var board_view: ?table_view.RuntimeTableView = null;
    var calendar_view: ?table_view.RuntimeTableView = null;
    var plain_view: ?table_view.RuntimeTableView = null;
    for (artifact.cells.items) |cell| {
        if (!cell.isDef()) continue;
        const name = ws.symbols.name(cell.name);
        const bits = ws.cellValue(cell.id) orelse continue;
        const val_ty = output_mod.cellValueType(&artifact, cell);
        if (std.mem.eql(u8, name, "b")) board_view = table_view.RuntimeTableView.init(&ws.types, val_ty, bits);
        if (std.mem.eql(u8, name, "c")) calendar_view = table_view.RuntimeTableView.init(&ws.types, val_ty, bits);
        if (std.mem.eql(u8, name, "t")) plain_view = table_view.RuntimeTableView.init(&ws.types, val_ty, bits);
    }
    const board = board_view orelse return error.MissingBoardFace;
    try std.testing.expectEqual(table_view.TableFace.board, board.face);
    try std.testing.expectEqualStrings("Stage", board.faceColumn());
    const calendar = calendar_view orelse return error.MissingCalendarFace;
    try std.testing.expectEqual(table_view.TableFace.calendar, calendar.face);
    try std.testing.expectEqualStrings("Due", calendar.faceColumn());
    const plain = plain_view orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(table_view.TableFace.table, plain.face);
    try std.testing.expectEqualStrings("", plain.faceColumn());
}

// A tone helper returns a :view cell in view.table; a format on one arm sets the column's program.
test "presentation chosen in a helper or an arm reaches the projected column" {
    const source =
        \\> tone = fn v -> if v > 1 -> danger (~ \(v)) else -> success (~ \(v))
        \\> usd = format.money "USD"
        \\> t = |A| 1 2
        \\> t |> view.table A X = (tone A) Y = (if A > 1 -> usd A else -> A)
        \\> t |> select A B = (A |> usd) |> group A Paid = (sum B) N = count
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("helper-tone.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const result = artifact.cells.items[3];
    const bits = ws.cellValue(result.id).?;
    const table = table_view.RuntimeTableView.init(&ws.types, result.ty, bits).?;
    try std.testing.expectEqual(obj_mod.Mark.success, table.cellView(1, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.danger, table.cellView(1, 1).?.markKind());
    try std.testing.expectEqual(.money, table.columnPresentation(2).format);

    // A sum over a formatted column keeps the column's format; a count is plain.
    const grouped_cell = artifact.cells.items[4];
    const grouped = table_view.RuntimeTableView.init(&ws.types, grouped_cell.ty, ws.cellValue(grouped_cell.id).?).?;
    try std.testing.expectEqual(.money, grouped.columnPresentation(1).format);
    try std.testing.expectEqual(.canonical, grouped.columnPresentation(2).format);
}

test "a captured helper's tone renders beside a button column in view.table" {
    const source =
        \\> classify = fn :string stage :int value -> if stage == "Won" -> "closed" if value > 1000 -> "cold" else -> "fresh"
        \\> tone = fn risk -> if risk == "cold" -> danger risk if risk == "closed" -> dim risk else -> success risk
        \\> deals = |Company Stage Value| A Won 500 B Lead 2000 C Lead 100
        \\> deals |> view.table Company Stage Value Risk = (tone (classify Stage Value)) Ping = (if Stage == "Won" -> "" else -> button "Follow up" (print Company))
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("captured-tone.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const result = artifact.cells.items[3];
    const table = table_view.RuntimeTableView.init(&ws.types, result.ty, ws.cellValue(result.id).?).?;
    try std.testing.expectEqual(obj_mod.Mark.dim, table.cellView(3, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.danger, table.cellView(3, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.success, table.cellView(3, 2).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.button, table.cellView(4, 1).?.markKind());
}

// Labels are stored in the column's presentation program: preserved across picks, dropped at
// reducers (which keep the format), while code and lookups keep using the identifier.
test "a column label shows to readers and stops at a reducer" {
    const source =
        \\> usd = format.money "USD"
        \\> t = |Company (Value |> usd |> label "Deal value")| A 100 B 250
        \\> t |> select Company Value
        \\> t |> group Company Paid = (sum Value)
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("labelled.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const picked = artifact.cells.items[2];
    const picked_table = table_view.RuntimeTableView.init(&ws.types, picked.ty, ws.cellValue(picked.id).?).?;
    try std.testing.expectEqualStrings("Deal value", picked_table.columnLabel(&ws.types, 1));
    try std.testing.expectEqualStrings("Value", picked_table.columnName(&ws.types, 1));
    try std.testing.expectEqual(.money, picked_table.columnPresentation(1).format);

    const grouped = artifact.cells.items[3];
    const grouped_table = table_view.RuntimeTableView.init(&ws.types, grouped.ty, ws.cellValue(grouped.id).?).?;
    try std.testing.expectEqualStrings("Paid", grouped_table.columnLabel(&ws.types, 1));
    try std.testing.expectEqual(.money, grouped_table.columnPresentation(1).format);

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try table_text.formatDisplayValue(&ws.types, picked.ty, ws.cellValue(picked.id).?, .utc, &text.writer);
    try std.testing.expect(std.mem.startsWith(u8, text.writer.buffered(), "Company Deal value"));
}

test "lookup defaults and or-else keep column format without keeping seat" {
    const source =
        \\> usd = format.money "USD"
        \\> menu = |Item (Price |> usd |> label "Unit price")| Coffee 4 Tea 3
        \\> orders = |Item| Coffee Cake
        \\> orders |> lookup menu Item Price = 0
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("lookup-format.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const joined = artifact.cells.items[3];
    const table = table_view.RuntimeTableView.init(&ws.types, joined.ty, ws.cellValue(joined.id).?).?;
    const pres = table.columnPresentation(1);
    try std.testing.expectEqual(.money, pres.format);
    try std.testing.expectEqual(.inferred, pres.control);
    try std.testing.expectEqualStrings("Price", table.columnLabel(&ws.types, 1));
}

// A program only known at run time (a total over another def's formatted column) is published
// by the run with its value: the cell shows money, and so does a cell that reads it.
test "a cell publishes a run-time program and its readers take it from the slot" {
    const source =
        \\> usd = format.money "USD"
        \\> sales = |Item (Amount |> usd)| a 10 b 20.5
        \\> net = sales |> aggregate sum Amount
        \\> net
        \\> sales.1.Amount
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("published-format.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for ([_]usize{ 2, 3, 4 }) |index| {
        const cell = artifact.cells.items[index];
        const presented = output_mod.cellPresentation(&ws, &artifact, cell.id) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@import("kiki_presentation").Format.money, presented.spec.format);
    }
}

test "multiple or-else columns in one select vectorize to col_coalesce" {
    const source =
        \\> t = |a b| 1 2 null null
        \\> t |> select x = (a or-else 10) y = (b or-else 20)
    ;
    try expectSsaContains(source, &.{ "col_coalesce", "make_table_cols" });
    try expectSsaLacks(source, "table_apply");
    try expectSsaLacks(source, "exec_plan");
}

test "structured project supports out-of-order extend dependencies and per-column fallback beside action" {
    const doc =
        \\> choose = fn r -> if r.Price > 1 -> r.Price + choose {Price = r.Price - 1 Qty = r.Qty} else -> r.Qty
        \\> t = |Price Qty| 3 10 1 5
        \\> e = t |> extend Tax = (Price * 2) Price = (Price + Tax)
        \\> e
        \\> m = t |> view.table Price Score = (choose $) Go = (button "Go" (print Price))
        \\> m
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    // Row 0: Tax = 6, Price = 3 + 6 = 9; Row 1: Tax = 2, Price = 1 + 2 = 3
    try std.testing.expect(std.mem.find(u8, out.written(), "9") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "6") != null);
    // Row 0: choose(3, 10) = 3 + 2 + 10 = 15; Row 1: choose(1, 5) = 5
    try std.testing.expect(std.mem.find(u8, out.written(), "15") != null);
}

test "lookup followed by view.table applies conditional links and styles on matched rows" {
    const doc =
        \\> orders = |Id| 1 2 99
        \\> catalog = |Id Label Url| 1 "Alpha" "https://a.test" 2 "Beta" "https://b.test"
        \\> joined = orders |> lookup catalog Id
        \\> joined |> view.table Id Label = (if Label == null -> "" else -> link (Url or-else "") (if Id == 1 -> bold (Label or-else "") else -> danger (Label or-else "")))
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const cell = artifact.cells.items[3];
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
    const v0 = table.cellView(1, 0).?;
    const v1 = table.cellView(1, 1).?;
    try std.testing.expectEqual(obj_mod.Mark.link, v0.markKind());
    try std.testing.expectEqualStrings("https://a.test", v0.paramText());
    try std.testing.expectEqual(obj_mod.Mark.bold, obj_mod.ViewObject.fromBits(v0.items()[0].a).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.link, v1.markKind());
    try std.testing.expectEqualStrings("https://b.test", v1.paramText());
    try std.testing.expectEqual(obj_mod.Mark.danger, obj_mod.ViewObject.fromBits(v1.items()[0].a).?.markKind());
    try std.testing.expect(table.cellView(1, 2) == null);
}

test "single-pass effectful view.table preserves row keys, formats, styles, and links without re-running effects" {
    const doc =
        \\> usd = format.money "USD"
        \\> base = |Name Amt| Alice 10 Bob 30 |> select Name Amt = (Amt |> usd)
        \\> eff-val = fn x -> !bump x
        \\> handle !bump v -> resume (v * 2)
        \\  base |> view.table Name = (bold Name) Amt Bonus = ((eff-val Amt) |> usd) Flag = (if (eff-val Amt) > 30 -> danger "hi" else -> success "lo") Site = (link (concat "u/" Name) (concat (concat Name "-") (show (eff-val Amt))))
        \\> handle !bump v -> 1 + resume (v * 2)
        \\  r = base |> view.table Name = (bold Name) Amt Bonus = ((eff-val Amt) |> usd) Flag = (if (eff-val Amt) > 30 -> danger "hi" else -> success "lo") Site = (link (concat "u/" Name) (concat (concat Name "-") (show (eff-val Amt))))
        \\  0
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    for (artifact.cells.items) |cell| {
        try std.testing.expect(ws.cellFailure(cell.id) == null);
    }

    const base_tbl = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(artifact.cells.items[1].id).?);
    const res_cell = artifact.cells.items[3];
    const res_view = table_view.RuntimeTableView.init(&ws.types, res_cell.ty, ws.cellValue(res_cell.id).?).?;
    const res_tbl = res_view.value;

    // Row keys preserved from input table.
    try std.testing.expectEqual(base_tbl.rowKey(0), res_tbl.rowKey(0));
    try std.testing.expectEqual(base_tbl.rowKey(1), res_tbl.rowKey(1));

    // Display columns: 0=Name, 1=Amt, 2=Bonus, 3=Flag, 4=Site.
    try std.testing.expectEqual(.money, res_view.columnPresentation(1).format);
    try std.testing.expectEqual(.money, res_view.columnPresentation(2).format);
    try std.testing.expectEqual(obj_mod.Mark.bold, res_view.cellView(0, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.bold, res_view.cellView(0, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.success, res_view.cellView(3, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.danger, res_view.cellView(3, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.link, res_view.cellView(4, 0).?.markKind());
    try std.testing.expectEqualStrings("u/Alice", res_view.cellView(4, 0).?.paramText());
    try std.testing.expectEqualStrings("u/Bob", res_view.cellView(4, 1).?.paramText());

    // Exactly 2 rows * 3 effect calls = 6 total (no second pass for links or styles).
    try std.testing.expectEqual(@as(u64, 6), ws.cellValue(artifact.cells.items[4].id).?);
}

test "effectful view.table link column reusing string value register preserves label and target" {
    const doc =
        \\> pages = |Page| "team.ki" "rota.ki"
        \\> handle !resolve p -> resume p
        \\  pages |> view.table Open = (link (io.resolve "./\(Page)") Page)
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    for (artifact.cells.items) |cell| {
        try std.testing.expect(ws.cellFailure(cell.id) == null);
    }
    const cell = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
    const v0 = view.cellView(0, 0).?;
    const v1 = view.cellView(0, 1).?;
    try std.testing.expectEqual(obj_mod.Mark.link, v0.markKind());
    try std.testing.expectEqualStrings("./team.ki", v0.paramText());
    try std.testing.expectEqualStrings("team.ki", obj_mod.ptrFromInt(*obj_mod.StringObject, v0.items()[0].a).asSlice());
    try std.testing.expectEqual(obj_mod.Mark.link, v1.markKind());
    try std.testing.expectEqualStrings("./rota.ki", v1.paramText());
    try std.testing.expectEqualStrings("rota.ki", obj_mod.ptrFromInt(*obj_mod.StringObject, v1.items()[0].a).asSlice());
}

test "effectful expressions work across sort, aggregate, group, running, and computed chart columns" {
    const doc =
        \\> t = |Grp Name Val| a Alice 10 a Bob 30 b Cara 20
        \\> bump = fn x -> !bump x
        \\> handle !bump v -> resume (0 - v)
        \\  t |> sort (bump Val)
        \\> handle !bump v -> resume (0 - v)
        \\  [10 30 20] |> sort (bump $)
        \\> handle !bump v -> resume (v + 1)
        \\  t |> aggregate sum (bump Val)
        \\> handle !bump v -> resume (v + 1)
        \\  [10 20 30] |> aggregate sum (bump $)
        \\> handle !bump v -> resume (v * 10)
        \\  t |> group Grp Total = (sum (bump Val))
        \\> handle !bump v -> resume (v + 5)
        \\  t |> running Grp Acc = (sum (bump Val))
        \\> handle !bump v -> resume (v * 2)
        \\  t |> chart.bar x=Name y=(bump Val)
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    // Check every cell succeeded with zero diagnostics.
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    for (artifact.cells.items) |cell| {
        try std.testing.expect(ws.cellFailure(cell.id) == null);
    }

    // cell 2: sorted by -Val -> 30, 20, 10 (canonical col 2 = Val)
    const s_tbl = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(artifact.cells.items[2].id).?);
    var s_vals = obj_mod.SeqCursor.init(s_tbl.col(2).data);
    try std.testing.expectEqual(@as(i64, 30), s_vals.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 20), s_vals.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 10), s_vals.next().?.get(i64));

    // cell 3: [10, 30, 20] sorted by -$ -> [30, 20, 10]
    const sl_col = obj_mod.ptrFromInt(*obj_mod.Column, ws.cellValue(artifact.cells.items[3].id).?);
    var sl_cur = obj_mod.SeqCursor.init(sl_col);
    try std.testing.expectEqual(@as(i64, 30), sl_cur.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 20), sl_cur.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 10), sl_cur.next().?.get(i64));

    // cell 4 & 5: (10+1) + (30+1) + (20+1) = 63
    try std.testing.expectEqual(@as(u64, 63), ws.cellValue(artifact.cells.items[4].id).?);
    try std.testing.expectEqual(@as(u64, 63), ws.cellValue(artifact.cells.items[5].id).?);

    // cell 6: group Grp Total = sum (Val * 10) -> a: 400, b: 200 (canonical col 1 = Total)
    const g_tbl = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(artifact.cells.items[6].id).?);
    var g_totals = obj_mod.SeqCursor.init(g_tbl.col(1).data);
    try std.testing.expectEqual(@as(i64, 400), g_totals.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 200), g_totals.next().?.get(i64));

    // cell 7: running Acc = sum (Val + 5) by Grp -> a: 15, 50; b: 25 (canonical col 0 = Acc)
    const r_tbl = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(artifact.cells.items[7].id).?);
    var r_acc = obj_mod.SeqCursor.init(r_tbl.col(0).data);
    try std.testing.expectEqual(@as(i64, 15), r_acc.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 50), r_acc.next().?.get(i64));
    try std.testing.expectEqual(@as(i64, 25), r_acc.next().?.get(i64));

    // cell 8: chart cell produced a valid non-null chart object
    try std.testing.expect(ws.cellValue(artifact.cells.items[8].id).? != 0);
}

test "chained filters compose via masked col_apply without intermediate col_compact" {
    const source =
        \\> t = |A B C| 10 2 100 6 0 200 12 3 300
        \\> t |> filter B != 0 |> filter A / B > 4 |> aggregate count
    ;
    try expectSsaContains(source, &.{ "col_apply", "mask=", "col_reduce" });
    try expectSsaLacks(source, "col_compact");
}

test "deeply recursive query UDF runs on fiber stack without host-stack recursion limit" {
    const doc =
        \\> t = |X| 1
        \\> countdown = fn n ->
        \\    if n <= 0 -> 0
        \\    else -> (t |> select V = (countdown (n - 1)) |> aggregate sum V) + 1
        \\> countdown 80
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    for (artifact.cells.items) |cell| {
        try std.testing.expect(ws.cellFailure(cell.id) == null);
    }
    try std.testing.expectEqual(@as(u64, 80), ws.cellValue(artifact.cells.items[2].id).?);
}

fn formatStage(allocator: std.mem.Allocator, source: []const u8, stage: []const u8) ![]u8 {
    var ws = try workspace_mod.Workspace.initOwned(allocator);
    defer ws.deinit();
    ws.record_passes = true;
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var ctx: debug_ir.Context = .{ .source = source, .symbols = &ws.symbols, .types = &ws.types };
    defer ctx.deinit(allocator);
    try ssa_format.format(artifact.relational.?.at(stage).?, &ctx, &out.writer);
    return out.toOwnedSlice();
}

fn stageTagCount(source: []const u8, stage: []const u8, tag: ssa.OpTag) !usize {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var ws = try workspace_mod.Workspace.initOwned(gpa);
    defer ws.deinit();
    ws.record_passes = true;
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(gpa);
    return tagCount(artifact.relational.?.at(stage).?, tag);
}

test "plan_opt prunes unused columns across filter, sort, and select" {
    const source =
        \\> t = |Name Age City Email Bio| Alice 30 NYC "a@x" "bio1" Bob 15 LA "b@x" "bio2" Carol 25 SF "c@x" "bio3"
        \\> t |> filter Age > 18 |> sort -Age |> select Name
    ;
    const plan_text = try formatStage(std.testing.allocator, source, "plan");
    defer std.testing.allocator.free(plan_text);
    // Single fused plan with pruned column masks on scan and sort.
    try std.testing.expect(std.mem.find(u8, plan_text, "cols=0x") != null);
    try std.testing.expect(std.mem.find(u8, plan_text, "p1:") == null);
    // Only Age and Name are read from the 5-column table; sort gathers only Name + row_keys.
    try std.testing.expectEqual(@as(usize, 2), try stageTagCount(source, "kernel", .get_field));
    try std.testing.expectEqual(@as(usize, 2), try stageTagCount(source, "kernel", .col_gather));
    try expectSsaLacks(source, "exec_plan");
}

test "plan_opt prunes unused columns across lookup join" {
    const source =
        \\> orders = |OrderId Item Qty Note| 1 Coffee 2 "hot" 2 Tea 5 "iced"
        \\> catalog = |Item Price Cost Category Supplier| Coffee 4 1 Drink Acme Tea 3 1 Drink Beta
        \\> orders |> lookup catalog Item |> select OrderId Price
    ;
    const plan_text = try formatStage(std.testing.allocator, source, "plan");
    defer std.testing.allocator.free(plan_text);
    try std.testing.expect(std.mem.find(u8, plan_text, "lookup") != null);
    try std.testing.expect(std.mem.find(u8, plan_text, "cols=0x") != null);
    // Only Price is taken from catalog (Cost, Category, Supplier are pruned).
    try std.testing.expectEqual(@as(usize, 1), try stageTagCount(source, "kernel", .col_take));
    // 2 fields from orders (OrderId, Item) + 2 from catalog (Item, Price) = 4 get_fields total.
    try std.testing.expectEqual(@as(usize, 4), try stageTagCount(source, "kernel", .get_field));
}

test "plan_opt pushes pure filters below sort, project, and join" {
    // 1. Push below sort
    {
        const source =
            \\> t = |Name Age| Alice 30 Bob 15 Carol 25
            \\> t |> sort -Age |> filter Age > 18
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        const sort_pos = std.mem.find(u8, plan_text, "sort").?;
        const filter_pos = std.mem.find(u8, plan_text, "filter").?;
        try std.testing.expect(sort_pos < filter_pos);
    }
    // 2. Push below pure extend/project
    {
        const source =
            \\> t = |Name Age| Alice 30 Bob 15 Carol 25
            \\> t |> extend Double = (Age * 2) |> filter Age > 18
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        const proj_pos = std.mem.find(u8, plan_text, "project").?;
        const filter_pos = std.mem.find(u8, plan_text, "filter").?;
        try std.testing.expect(proj_pos < filter_pos);
    }
    // 3. Push left-table filter below lookup join
    {
        const source =
            \\> orders = |OrderId Item Qty| 1 Coffee 2 2 Tea 5
            \\> catalog = |Item Price| Coffee 4 Tea 3
            \\> orders |> lookup catalog Item |> filter Qty > 3
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        const join_pos = std.mem.find(u8, plan_text, "lookup").?;
        const filter_pos = std.mem.find(u8, plan_text, "filter").?;
        try std.testing.expect(join_pos < filter_pos);
    }
}

test "plan_opt does not push filter past trapping or effectful computed columns" {
    // Trapping division in extend: row (1, 0) must still trap even though filter checks Price > 5.
    {
        const doc =
            \\> t = |Price Qty| 10 2 1 0
            \\> handle !div-by-zero -> -1
            \\  t |> extend Ratio = (Price / Qty) |> filter Price > 5 |> aggregate count
        ;
        const plan_text = try formatStage(std.testing.allocator, doc, "plan");
        defer std.testing.allocator.free(plan_text);
        const filter_pos = std.mem.find(u8, plan_text, "filter").?;
        const proj_pos = std.mem.find(u8, plan_text, "project").?;
        try std.testing.expect(filter_pos < proj_pos);

        var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
        defer ws.deinit();
        const file = try ws.repo.createFile("main.ki", 0o100644);
        try file.insert(0, doc);
        const src = file.asConst();
        var artifact = try ws.update(&src);
        defer artifact.deinit(std.testing.allocator);
        try ws.runToIdle();
        try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -1))), ws.cellValue(artifact.cells.items[1].id).?);
    }
    // Effectful computed column: !bump must still run for all rows (not skipped by filter).
    {
        const doc =
            \\> t = |Price| 10 1
            \\> handle !bump v -> 1 + resume v
            \\  r = t |> extend B = (!bump Price) |> filter Price > 5
            \\  0
        ;
        const plan_text = try formatStage(std.testing.allocator, doc, "plan");
        defer std.testing.allocator.free(plan_text);
        const filter_pos = std.mem.find(u8, plan_text, "filter").?;
        const proj_pos = std.mem.find(u8, plan_text, "project").?;
        try std.testing.expect(filter_pos < proj_pos);

        var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
        defer ws.deinit();
        const file = try ws.repo.createFile("main.ki", 0o100644);
        try file.insert(0, doc);
        const src = file.asConst();
        var artifact = try ws.update(&src);
        defer artifact.deinit(std.testing.allocator);
        try ws.runToIdle();
        try std.testing.expectEqual(@as(u64, 2), ws.cellValue(artifact.cells.items[1].id).?);
    }
}

test "plan_opt eliminates redundant sorts and fuses consecutive sorts while preserving order-sensitive ones" {
    // Drop pure sort before order-invariant int sum aggregate.
    {
        const source =
            \\> t = |Name Age| Alice 30 Bob 25 Carol 40
            \\> t |> sort -Age |> aggregate sum Age
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        try std.testing.expect(std.mem.find(u8, plan_text, "sort") == null);
        try std.testing.expectEqual(@as(usize, 0), try stageTagCount(source, "kernel", .col_order));
    }
    // Drop pure sort before non-nest order-invariant group (only group's own col_order remains).
    {
        const source =
            \\> t = |Dept Age| Eng 30 Sales 25 Eng 40
            \\> t |> sort -Age |> group Dept Total = (sum Age)
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        try std.testing.expect(std.mem.find(u8, plan_text, "sort") == null);
        try std.testing.expectEqual(@as(usize, 1), try stageTagCount(source, "kernel", .col_order));
    }
    // Fuse consecutive pure sorts into one col_order.
    {
        const source =
            \\> t = |Dept Age| Eng 30 Sales 25 Eng 20 Sales 40
            \\> t |> sort Age |> sort Dept
        ;
        try std.testing.expectEqual(@as(usize, 1), try stageTagCount(source, "kernel", .col_order));
    }
    // Preserve sort before group with nest (nested sub-table row order is observable).
    {
        const source =
            \\> t = |Dept Age| Eng 30 Sales 25 Eng 40
            \\> t |> sort -Age |> group Dept
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        try std.testing.expect(std.mem.find(u8, plan_text, "sort") != null);
    }
    // Preserve sort before float sum aggregate (floating-point addition is not strictly associative).
    {
        const source =
            \\> t = |:float Amt| 1.0 2.0 3.0
            \\> t |> sort -Amt |> aggregate sum Amt
        ;
        const plan_text = try formatStage(std.testing.allocator, source, "plan");
        defer std.testing.allocator.free(plan_text);
        try std.testing.expect(std.mem.find(u8, plan_text, "sort") != null);
    }
}

test "query pipeline with multi-block hoisted expression lowers cleanly without single-block cliff" {
    const doc =
        \\> flag = true
        \\> t = |Name Age| Alice 30 Bob 15 Carol 25
        \\> t |> filter Age > (if flag -> 18 else -> 0) |> sort -Age |> select Name
    ;
    try expectSsaLacks(doc, "exec_plan");

    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(artifact.cells.items[2].id).?);
    try std.testing.expectEqual(@as(usize, 2), tbl.row_count);
}
