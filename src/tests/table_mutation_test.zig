//! Tests for authored table mutations, column edits, and provider writes.

const std = @import("std");
const table_view = @import("../runtime/table_view.zig");
const source_codec = @import("../workspace/source_codec.zig");
const source_edit = @import("../workspace/source_edit.zig");
const check = @import("../compiler/check.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const parse = @import("../compiler/parse.zig");
const source_mod = @import("../base/source.zig");
const type_table = @import("../runtime/type_table.zig");
const cell_mod = @import("../compiler/cell.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const table_mutation = @import("../workspace/table_mutation.zig");
const vm_mod = @import("../runtime/vm.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");

const Workspace = workspace_mod.Workspace;
const CellStatus = workspace_mod.CellStatus;
const TableMutation = workspace_mod.TableMutation;
const TableMutationPlan = workspace_mod.TableMutationPlan;
const TableMutationResult = workspace_mod.TableMutationResult;
const addTestSource = helpers.addTestSource;
const updateAndRun = helpers.updateAndRun;
const repoHasPath = helpers.repoHasPath;

test "identity-preserving queries retain row domains and source columns" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 20 Cara 40
        \\> people |> filter Age >= 20 |> sort -Age |> select Name Score = Age + 1
        \\> people |> select Score = Age + 1 Name |> reverse
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    const result = artifact.cells.items[1];
    const bits = workspace.cellValue(result.id).?;
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, bits).?;
    try std.testing.expectEqual(@as(usize, 3), view.rowCount());
    const cara_key = view.rowKey(0).?;
    const alice_key = view.rowKey(1).?;
    const bob_key = view.rowKey(2).?;
    try std.testing.expect(cara_key != 0 and alice_key != 0 and bob_key != 0);
    try std.testing.expect(cara_key != alice_key and cara_key != bob_key and alice_key != bob_key);
    try std.testing.expectEqual(@as(?usize, 1), view.rowOfKey(alice_key));
    try std.testing.expectEqual(@as(u64, 1), view.columnLineage(0));
    try std.testing.expectEqual(obj_mod.no_column_lineage, view.columnLineage(1));
    const name_key = view.columnKey(&workspace.types, 0).?;
    const score_key = view.columnKey(&workspace.types, 1).?;
    const reordered_result = artifact.cells.items[2];
    const reordered = table_view.RuntimeTableView.init(&workspace.types, reordered_result.ty, workspace.cellValue(reordered_result.id).?).?;
    try std.testing.expectEqual(score_key, reordered.columnKey(&workspace.types, 0).?);
    try std.testing.expectEqual(name_key, reordered.columnKey(&workspace.types, 1).?);
    const table_source = view.source();
    try std.testing.expect(table_source.isSelector());
    const origin_atom: source_mod.Atom = @bitCast(table_source.target);
    try std.testing.expect(artifact.parse.tree.nodeByAtom(origin_atom, .table) != null);
    try std.testing.expectEqualStrings("Cara", view.cellString(0, 0).?);
}

test "bulk table insert writes logical rows into the literal" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| Existing false
        \\> incoming = [{Done = true Title = "Quote \"and line\n"} {Done = false Title = "Second"}]
        \\> table_batch = |Title Done| Third true
        \\> empty_batch = |:string Title :bool Done|
        \\> add = table.insert tasks incoming
        \\> add-table = table.insert tasks table_batch
        \\> add-empty = table.insert tasks empty_batch
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.parse.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[4].id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[5].id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[6].id));

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Done| Existing false "Quote \"and line\n" true Second false Third true
        \\> incoming = [{Done = true Title = "Quote \"and line\n"} {Done = false Title = "Second"}]
        \\> table_batch = |Title Done| Third true
        \\> empty_batch = |:string Title :bool Done|
        \\> add = table.insert tasks incoming
        \\> add-table = table.insert tasks table_batch
        \\> add-empty = table.insert tasks empty_batch
    , rendered);
}

test "table mutation tasks park until an asynchronous executor acknowledges the transaction" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| Existing false
        \\> add = table.insert tasks [{Title = "Later" Done = true}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});

    const task = artifact.cells.items[1].id;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(task));
    try std.testing.expect(!workspace.awaitingInput(task));
    {
        const before = try source.render(std.testing.allocator);
        defer std.testing.allocator.free(before);
        try std.testing.expect(std.mem.find(u8, before, "Later true") == null);
    }

    var plan = host.plan.?;
    host.plan = null;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.submitTableMutation(task, .applied));
    try std.testing.expect(workspace.taskFailure(task) == null);
    const after = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expect(std.mem.find(u8, after, "Later true") != null);
}

test "literal cell planner resolves source-atom rows and uses the shared string codec" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 20
        \\> people
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const cell = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, cell.ty, workspace.cellValue(cell.id).?).?;
    const row_key = view.rowKey(1).?;
    var plan = (try workspace.authoring().planTableCellEdit(
        view,
        row_key,
        0,
        .{ .text = "say \"hi\"\nnext" },
    )).?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.applyCellEdit(workspace.repo, &plan);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> people = |Name Age| Alice 30 "say \"hi\"\nnext" 20
        \\> people
    , rendered);

    // A stale grid cannot retarget its old column ordinal after the authored schema changes.
    const name_offset = std.mem.find(u8, rendered, "Name").?;
    const file = try workspace.repo.openFile(source.id);
    try file.delete(@intCast(name_offset), "Name".len);
    try file.insert(@intCast(name_offset), "Label");
    try std.testing.expect((try workspace.authoring().planTableCellEdit(
        view,
        row_key,
        0,
        .{ .text = "stale" },
    )) == null);
}

test "a row keeps its key through an edit of its first cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age|
        \\           Alice 30
        \\           Bob 20
        \\> people
    );
    const key_before = blk: {
        var artifact = try updateAndRun(&workspace, &source);
        defer artifact.deinit(std.testing.allocator);
        const cell = artifact.cells.items[1];
        const view = table_view.RuntimeTableView.init(&workspace.types, cell.ty, workspace.cellValue(cell.id).?).?;
        const key = view.rowKey(1).?;
        var plan = (try workspace.authoring().planTableCellEdit(
            view,
            key,
            0,
            .{ .text = "Robert" },
        )).?;
        defer plan.deinit(std.testing.allocator);
        try table_mutation.applyCellEdit(workspace.repo, &plan);
        break :blk key;
    };
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "Robert 20") != null);

    // The row's handle is the line break before it, which the cell edit never touched.
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const cell = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, cell.ty, workspace.cellValue(cell.id).?).?;
    try std.testing.expectEqual(key_before, view.rowKey(1).?);
}

test "a cell write keeps the column's quoting and the next cell's place" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> kids = |Id  Child   Stage      :bool Deposit|
        \\         1   Ada     "Wait"     true
        \\         2   Bob     "Offered"  false
        \\> kids
        \\> go = table.update kids (kids |> filter Id == 2) {Stage = "Enrolled"}
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const cell = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, cell.ty, workspace.cellValue(cell.id).?).?;

    // A grid edit: the cell was quoted, so the bareword stays quoted, and the shorter value
    // gives the difference back as padding so Deposit does not move.
    var edit = (try workspace.authoring().planTableCellEdit(
        view,
        view.rowKey(0).?,
        2,
        .{ .text = "Go" },
    )).?;
    defer edit.deinit(std.testing.allocator);
    try table_mutation.applyCellEdit(workspace.repo, &edit);

    // A task-lane update through the same codec: Enrolled is longer than Offered by one, so the
    // gap shrinks by one and Deposit still does not move.
    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});
    const task = artifact.cells.items[2].id;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(task));
    var plan = host.plan.?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> kids = |Id  Child   Stage      :bool Deposit|
        \\         1   Ada     "Go"       true
        \\         2   Bob     "Enrolled" false
        \\> kids
        \\> go = table.update kids (kids |> filter Id == 2) {Stage = "Enrolled"}
    , rendered);
}

test "an inserted row is padded to the columns of the row above it" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> kids = |Id  Child   Stage|
        \\         1   Ada     "Wait"
        \\> add = table.insert kids [{Id = 2 Child = "Bo" Stage = "Offered"}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(artifact.cells.items[1].id));
    var plan = host.plan.?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> kids = |Id  Child   Stage|
        \\         1   Ada     "Wait"
        \\         2   Bo      "Offered"
        \\> add = table.insert kids [{Id = 2 Child = "Bo" Stage = "Offered"}]
    , rendered);
}

test "rows inserted into a header with no rows go on lines of their own" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> lines = |:string Count :string Item :int Qty|
        \\> add = table.insert lines [{Count = "c1" Item = "Rice" Qty = 0} {Count = "c1" Item = "Soup" Qty = 4}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(artifact.cells.items[1].id));
    var plan = host.plan.?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> lines = |:string Count :string Item :int Qty|
        \\           c1            Rice         0
        \\           c1            Soup         4
        \\> add = table.insert lines [{Count = "c1" Item = "Rice" Qty = 0} {Count = "c1" Item = "Soup" Qty = 4}]
    , rendered);
}

test "a write fills an optional column with a plain value and a key column with a given key" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> lines = |@key Count :int? Qty :string? Who|
        \\           c1            _         _
        \\> add = fn :string id :int qty -> table.insert lines [{Count = id Qty = qty Who = "Ana"}]
        \\> fill = table.update lines (lines |> filter Count == "c1") {Qty = 7 Who = "Bo"}
        \\> more = add "c2" 4
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});

    // Each plan is placed against the text as it stands, so each applies before the next plans.
    for ([_]usize{ 2, 3 }) |cell| {
        host.plan = null;
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(artifact.cells.items[cell].id));
        var plan = host.plan.?;
        defer plan.deinit(std.testing.allocator);
        try table_mutation.apply(workspace.repo, &plan);
    }

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "c1            7         Bo\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "c2            4         Ana\n") != null);
}

test "an inserted query fills an optional column with null" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> slots = |Shift Role| Morning Intake Afternoon Driver
        \\> rota = |Shift Role :string? Who| Morning Intake "Ann"
        \\> add = table.insert rota (slots |> select Shift Role Who = null)
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse return .{ .rejected = reason };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});

    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(artifact.cells.items[2].id));
    var plan = host.plan.?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\"Ann\" Morning Intake _ Afternoon Driver _\n") != null);
}

test "realign touches whitespace only and gives every column one width" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> kids = |Id Child  :bool Ok|
        \\     1 "Ada Park" true
        \\         22   Bo  false
        \\> kids
    );
    var plan = switch (try workspace.authoring().planTableRealign(source.id, @intCast(std.mem.find(u8, "> kids = |Id", "Id").?))) {
        .ok => |p| p,
        else => return error.TestUnexpectedResult,
    };
    defer plan.deinit(std.testing.allocator);
    for (plan.edits) |edit| {
        for (edit.replacement) |byte| try std.testing.expectEqual(@as(u8, ' '), byte);
    }
    try table_mutation.apply(workspace.repo, &plan);

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> kids = |Id  Child       :bool Ok|
        \\          1   "Ada Park"  true
        \\          22  Bo          false
        \\> kids
    , rendered);
}

fn expectColumnEdit(source: []const u8, expected: []const u8, comptime plan: anytype) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try addTestSource(&workspace, source);
    try plan(&workspace, file.id, source);
    const rendered = try file.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(expected, rendered);
}

fn insertAt(comptime needle: []const u8, comptime side: source_edit.ColumnSide, comptime name: []const u8) fn (*Workspace, source_mod.FileId, []const u8) anyerror!void {
    return struct {
        fn run(workspace: *Workspace, module: source_mod.FileId, source: []const u8) anyerror!void {
            var plan = switch (try workspace.authoring().planTableColumnInsert(module, .{ .at = @intCast(std.mem.find(u8, source, needle).?) }, side, name)) {
                .ok => |p| p,
                .not_applicable => return error.TestUnexpectedResult,
                .rejected => |reason| {
                    std.debug.print("refused: {s}\n", .{reason});
                    return error.TestUnexpectedResult;
                },
            };
            defer plan.deinit(std.testing.allocator);
            try table_mutation.apply(workspace.repo, &plan);
        }
    }.run;
}

fn deleteAt(comptime needle: []const u8) fn (*Workspace, source_mod.FileId, []const u8) anyerror!void {
    return struct {
        fn run(workspace: *Workspace, module: source_mod.FileId, source: []const u8) anyerror!void {
            var planned = switch (try workspace.authoring().planTableColumnDelete(module, .{ .at = @intCast(std.mem.find(u8, source, needle).?) })) {
                .ok => |p| p,
                .not_applicable => return error.TestUnexpectedResult,
                .rejected => |reason| {
                    std.debug.print("refused: {s}\n", .{reason});
                    return error.TestUnexpectedResult;
                },
            };
            defer planned.deinit(std.testing.allocator);
            try table_mutation.apply(workspace.repo, &planned.plan);
        }
    }.run;
}

test "a column insert writes the header item and a placeholder in every kept row" {
    // Right of the caret's column, from a cell.
    try expectColumnEdit(
        \\> users = |Name Age|
        \\    Alice 30
        \\    Bob   20
    ,
        \\> users = |Name Age City|
        \\    Alice 30 _
        \\    Bob   20 _
    , insertAt("30", .right, "City"));
    // Left of the caret's column, from the header; a row set aside for its cell count is left
    // as it is.
    try expectColumnEdit(
        \\> users = |Name Age|
        \\    Alice 30
        \\    Bob
    ,
        \\> users = |Name Email Age|
        \\    Alice _ 30
        \\    Bob
    , insertAt("Age", .left, "Email"));
    // A one-line table, with rows on the header line.
    try expectColumnEdit("> users = |Name Age| Alice 30 Bob 20", "> users = |Id Name Age| _ Alice 30 _ Bob 20", insertAt("Name", .left, "Id"));
}

test "a column insert refuses a name the table uses or that is not a plain name" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = "> n = 1\n> users = |Name Age| Alice 30";
    const file = try addTestSource(&workspace, source);
    const pos: u32 = @intCast(std.mem.find(u8, source, "Age").?);
    for ([_][]const u8{ "Age", "", "two words", "x)", ":int Price" }) |name| {
        switch (try workspace.authoring().planTableColumnInsert(file.id, .{ .at = pos }, .right, name)) {
            .rejected => |reason| try std.testing.expect(reason.len != 0),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect((try workspace.authoring().planTableColumnInsert(file.id, .{ .at = 0 }, .right, "City")) == .not_applicable);
}

test "a column delete removes the header item, decorations and all, and the column's cells" {
    try expectColumnEdit(
        \\> users = |Name Age City|
        \\    Alice 30 Paris
        \\    Bob   20
    ,
        \\> users = |Name City|
        \\    Alice Paris
        \\    Bob   20
    , deleteAt("Age"));
    try expectColumnEdit(
        \\> users = |@key Id Name|
        \\    a1 Alice
    ,
        \\> users = |Name|
        \\    Alice
    , deleteAt("a1"));
    try expectColumnEdit("> users = |Name :int Age| Alice 30 Bob 20", "> users = |Name| Alice Bob", deleteAt("30"));

    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source =
        \\> users = |@key Id Name|
        \\    a1 Alice
        \\    _  Bob
    ;
    const file = try addTestSource(&workspace, source);
    var planned = switch (try workspace.authoring().planTableColumnDelete(file.id, .{ .at = @intCast(std.mem.find(u8, source, "Id").?) })) {
        .ok => |p| p,
        else => return error.TestUnexpectedResult,
    };
    defer planned.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Id", planned.name);
    try std.testing.expectEqualStrings("users", planned.table);
    try std.testing.expectEqual(@as(usize, 1), planned.values);
    try std.testing.expect(planned.key);
}

test "a column delete keeps a table's last column" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try addTestSource(&workspace, "> one = |Name| Alice");
    switch (try workspace.authoring().planTableColumnDelete(file.id, .{ .at = 12 })) {
        .rejected => |reason| try std.testing.expectEqualStrings("a table keeps at least one column", reason),
        else => return error.TestUnexpectedResult,
    }
}

fn expectColumnRename(source_text: []const u8, needle: []const u8, name: []const u8, expected: []const u8, exported: bool) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace, source_text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    const target: source_edit.ColumnTarget = .{ .at = @intCast(std.mem.find(u8, source_text, needle).?) };
    var facts = (try workspace.authoring().tableColumnFacts(&artifact, &source, target)).?;
    defer facts.deinit(std.testing.allocator);
    try std.testing.expectEqual(exported, facts.exported);
    var plan = switch (try workspace.authoring().planTableColumnRename(&artifact, &source, target, name)) {
        .ok => |p| p,
        .not_applicable => return error.TestUnexpectedResult,
        .rejected => |reason| {
            std.debug.print("refused: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
    };
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(expected, rendered);
}

test "a column rename rewrites the header name and the column's uses through queries" {
    try expectColumnRename(
        \\> users = |Name @key Age City|
        \\    Alice 30 Paris
        \\    Bob   20 Rome
        \\> a = users |> filter Age > 18 |> select Name Age Copy = Age
        \\> b = a |> sort -Age
        \\> c = users.Age
        \\> d = users |> group City Total = (sum Age)
        \\> e = users |> extend Old = (Age > 25) |> select -City -Age
        \\> f = users |> select Age = (Age + 1) |> filter Age > 1
        \\> g = users |> select Copy = Age |> filter Copy > 1
        \\> h = users |> select Name (Age |> format.number 0 0) |> sort -Age
        \\> k = users |> extend (Age |> format.number 0 0) |> filter Age > 20
        \\> v = users |> view.table Name Label = (bold (~ \(Age)))
    , "@key Age", "Years",
        \\> users = |Name @key Years City|
        \\    Alice 30 Paris
        \\    Bob   20 Rome
        \\> a = users |> filter Years > 18 |> select Name Years Copy = Years
        \\> b = a |> sort -Years
        \\> c = users.Years
        \\> d = users |> group City Total = (sum Years)
        \\> e = users |> extend Old = (Years > 25) |> select -City -Years
        \\> f = users |> select Age = (Years + 1) |> filter Age > 1
        \\> g = users |> select Copy = Years |> filter Copy > 1
        \\> h = users |> select Name (Years |> format.number 0 0) |> sort -Years
        \\> k = users |> extend (Years |> format.number 0 0) |> filter Years > 20
        \\> v = users |> view.table Name Label = (bold (~ \(Years)))
    , false);
}

test "a column rename leaves another table's same-named column and says when the table is exported" {
    try expectColumnRename(
        \\> pets = |Name Age| Rex 3
        \\> export users = |Name Age| Alice 30
        \\> a = pets |> filter Age > 1
        \\> b = users |> filter Age > 1
    , "Age| Alice", "Years",
        \\> pets = |Name Age| Rex 3
        \\> export users = |Name Years| Alice 30
        \\> a = pets |> filter Age > 1
        \\> b = users |> filter Years > 1
    , true);
}

test "a column rename refuses a name the table uses, the same name, or a name that is not one word" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const text = "> users = |Name Age| Alice 30";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    const at: u32 = @intCast(std.mem.find(u8, text, "Age").?);
    switch (try workspace.authoring().planTableColumnRename(&artifact, &source, .{ .at = at }, "Name")) {
        .rejected => |reason| try std.testing.expectEqualStrings("the table already has a column with that name", reason),
        else => return error.TestUnexpectedResult,
    }
    switch (try workspace.authoring().planTableColumnRename(&artifact, &source, .{ .at = at }, "Age")) {
        .rejected => |reason| try std.testing.expectEqualStrings("the column already has that name", reason),
        else => return error.TestUnexpectedResult,
    }
    switch (try workspace.authoring().planTableColumnRename(&artifact, &source, .{ .at = at }, "two words")) {
        .rejected => |reason| try std.testing.expectEqualStrings("a column name is one word, like Price or due_date", reason),
        else => return error.TestUnexpectedResult,
    }
}

test "insert fills a string key column the row leaves out" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    workspace.env().io = std.testing.io; // keys are drawn from the host's randomness

    const source = try addTestSource(&workspace,
        \\> kids = |@key Id Child|
        \\         a1  Ada
        \\> add = table.insert kids [{Child = "Bob"}]
        \\> plain = |Id Child| a1 Ada
        \\> bad = table.insert plain [{Child = "Bob"}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    // Key-column insert facts are value-scoped to `kids`, so the same-shaped unkeyed table
    // `plain` rejects omitting `Id` statically at type-check time.
    try std.testing.expectEqual(@as(usize, 1), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[1].status);
    try std.testing.expectEqual(cell_mod.CellStatus.check_error, artifact.cells.items[3].status);

    const Host = struct {
        workspace: *Workspace,
        plan: ?TableMutationPlan = null,
        reason: []const u8 = "",

        fn callback(raw: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var reason: []const u8 = "";
            self.plan = (try self.workspace.authoring().planTableMutation(mutation, &reason)) orelse {
                self.reason = reason;
                return .{ .rejected = reason };
            };
            return .pending;
        }
    };
    var host: Host = .{ .workspace = &workspace };
    _ = workspace.setHost(.{ .context = &host, .mutate_table = Host.callback });
    defer _ = workspace.setHost(.{});
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_mutation, try workspace.runTask(artifact.cells.items[1].id));
    var plan = host.plan.?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.apply(workspace.repo, &plan);

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    const row_start = std.mem.find(u8, rendered, "Ada\n").? + "Ada\n".len;
    const row = rendered[row_start..std.mem.findScalarPos(u8, rendered, row_start, '\n').?];
    // "         kkkkkkkk Bob": a fresh bareword key in the Id column at the row above's column,
    // then Child one space on, since the key is wider than that column.
    try std.testing.expectEqualStrings("         ", row[0..9]);
    const key = row[9 .. 9 + table_mutation.key_len];
    try std.testing.expect(std.ascii.isAlphabetic(key[0]));
    for (key) |c| try std.testing.expect(std.ascii.isAlphanumeric(c));
    try std.testing.expectEqualStrings(" Bob", row[9 + table_mutation.key_len ..]);
}

test "bulk table delete removes selected authored rows and preserves others" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| Keep false Remove true AlsoKeep false RemoveToo true
        \\> tasks
        \\> selected = tasks |> filter Done |> select Title
        \\> remove = table.delete tasks selected
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const tasks_view = table_view.RuntimeTableView.init(&workspace.types, artifact.cells.items[1].ty, workspace.cellValue(artifact.cells.items[1].id).?).?;
    const keep_key = tasks_view.rowKey(0).?;
    const also_keep_key = tasks_view.rowKey(2).?;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[3].id));

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Done| Keep false AlsoKeep false
        \\> tasks
        \\> selected = tasks |> filter Done |> select Title
        \\> remove = table.delete tasks selected
    , rendered);

    var updated = try workspace.update(&source);
    defer updated.deinit(std.testing.allocator);
    try workspace.runToIdle();
    const updated_view = table_view.RuntimeTableView.init(&workspace.types, updated.cells.items[1].ty, workspace.cellValue(updated.cells.items[1].id).?).?;
    try std.testing.expectEqual(keep_key, updated_view.rowKey(0).?);
    try std.testing.expectEqual(also_keep_key, updated_view.rowKey(1).?);
}

test "rows on the header line and on their own lines make one table" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // The first row shares the header line, the rest have lines of their own, and one of
    // those is short: it is set aside, and the rows after it still stand.
    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30
        \\           Bob
        \\           Cara 40
        \\> people
        \\> remove = table.delete people (people |> filter Name == "Alice")
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(diagnostic.Code.table_row_arity_mismatch, artifact.check.?.diagnostics.items[0].code);
    const view = table_view.RuntimeTableView.init(&workspace.types, artifact.cells.items[1].ty, workspace.cellValue(artifact.cells.items[1].id).?).?;
    try std.testing.expectEqual(@as(usize, 2), view.rowCount());

    // A write to the line row keeps its columns; the header-line row has none to keep.
    const cara = view.rowKey(1).?;
    var plan = (try workspace.authoring().planTableCellEdit(
        view,
        cara,
        0,
        .{ .text = "Carolina" },
    )).?;
    defer plan.deinit(std.testing.allocator);
    try table_mutation.applyCellEdit(workspace.repo, &plan);

    // Deleting the header-line row takes the text from the header's bar to its last cell.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> people = |Name Age|
        \\           Bob
        \\           Carolina 40
        \\> people
        \\> remove = table.delete people (people |> filter Name == "Alice")
    , rendered);
}

test "bulk table delete removes the full physical span of the first multiline row" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Task               Cost  Done|
        \\           "Make coffee"      12    true
        \\           "Toast bread"      22    false
        \\           "Boil egg"         33    false
        \\           "Serve breakfast"  44    false
        \\> tasks
        \\> selected = tasks |> filter Done
        \\> remove = table.delete tasks selected
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[3].id));

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Task               Cost  Done|
        \\           "Toast bread"      22    false
        \\           "Boil egg"         33    false
        \\           "Serve breakfast"  44    false
        \\> tasks
        \\> selected = tasks |> filter Done
        \\> remove = table.delete tasks selected
    , rendered);

    var updated = try updateAndRun(&workspace, &source);
    defer updated.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), updated.check.?.diagnostics.items.len);
    const tasks_view = table_view.RuntimeTableView.init(&workspace.types, updated.cells.items[1].ty, workspace.cellValue(updated.cells.items[1].id).?).?;
    try std.testing.expectEqual(@as(usize, 3), tasks_view.rowCount());
}

test "task-time table selection projects captured keys through query identity" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Title Score| A 10 B 30 C 20
        \\> visible = tasks |> filter Score >= 20 |> sort -Score |> select Title Score
        \\> visible
        \\> archive = |:string Title :int Score|
        \\> unrelated = |Title Score| X 1
        \\> unrelated
        \\> copy = table.insert archive (table.selection tasks)
        \\> different = |Name Active| X true
        \\> inspect = task ((table.selection tasks |> aggregate count) + (table.selection different |> aggregate count))
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const visible_cell = artifact.cells.items[2];
    const visible = table_view.RuntimeTableView.init(&workspace.types, visible_cell.ty, workspace.cellValue(visible_cell.id).?).?;
    const unrelated_cell = artifact.cells.items[5];
    const unrelated = table_view.RuntimeTableView.init(&workspace.types, unrelated_cell.ty, workspace.cellValue(unrelated_cell.id).?).?;
    const copy = artifact.cells.items[6].id;

    // A noninteractive run has no selection handler; an interactive empty or unrelated
    // selection is instead a successful typed no-op.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(copy));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.unhandled_effect, workspace.taskFailure(copy).?.tag);
    try std.testing.expectEqual(
        scheduler_mod.RunTaskResult.done,
        try workspace.runAction(.{ .cell = copy }, .{ .table_selection = .{} }),
    );
    try std.testing.expect(workspace.taskFailure(copy) == null);
    const unrelated_key = unrelated.rowKey(0).?;
    try std.testing.expectEqual(
        scheduler_mod.RunTaskResult.done,
        try workspace.runAction(.{ .cell = copy }, .{ .table_selection = .{
            .source = unrelated.source(),
            .row_keys = &.{unrelated_key},
        } }),
    );

    // The captured order is deliberately C, B. Selection is gathered in the current target's
    // A, B, C order, so the appended batch is B, C.
    const captured = [_]u64{
        visible.rowKey(1).?,
        visible.rowKey(0).?,
    };
    try std.testing.expectEqual(
        scheduler_mod.RunTaskResult.done,
        try workspace.runAction(.{ .cell = copy }, .{ .table_selection = .{
            .source = visible.source(),
            .row_keys = &captured,
        } }),
    );
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Score| A 10 B 30 C 20
        \\> visible = tasks |> filter Score >= 20 |> sort -Score |> select Title Score
        \\> visible
        \\> archive = |:string Title :int Score|
        \\             B             30
        \\             C             20
        \\> unrelated = |Title Score| X 1
        \\> unrelated
        \\> copy = table.insert archive (table.selection tasks)
        \\> different = |Name Active| X true
        \\> inspect = task ((table.selection tasks |> aggregate count) + (table.selection different |> aggregate count))
    , rendered);
}

test "a parked task retains its captured table selection" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> tasks = |Title| Keep Remove
        \\> visible = tasks |> reverse
        \\> visible
        \\> work = fn ->
        \\    io.read-line
        \\    table.delete tasks (table.selection tasks)
        \\> remove = task (work)
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const visible_cell = artifact.cells.items[2];
    const visible = table_view.RuntimeTableView.init(&workspace.types, visible_cell.ty, workspace.cellValue(visible_cell.id).?).?;
    const remove = artifact.cells.items[4].id;
    const remove_key = visible.rowKey(0).?;
    try std.testing.expectEqual(
        scheduler_mod.RunTaskResult.awaiting_input,
        try workspace.runAction(.{ .cell = remove }, .{ .table_selection = .{
            .source = visible.source(),
            .row_keys = &.{remove_key},
        } }),
    );
    try std.testing.expect(try workspace.submitInput(remove, ""));

    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "|Title| Keep") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "Remove") == null);
}

test "table insert rejects scalar records and detached targets" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const scalar_source = try addTestSource(&workspace,
        \\> tasks = |Title Done| Keep false
        \\> bad = table.insert tasks {Title = "One" Done = false}
    );
    var scalar_artifact = try updateAndRun(&workspace, &scalar_source);
    defer scalar_artifact.deinit(std.testing.allocator);
    try std.testing.expect(scalar_artifact.check.?.diagnostics.items.len > 0);

    var other = try Workspace.initOwned(std.testing.allocator);
    defer other.deinit();
    const detached_source = try addTestSource(&other,
        \\> tasks = |Title Done| Keep false Remove true
        \\> doubled = concat tasks tasks
        \\> bad = table.insert doubled |Title Done| Extra false
    );
    var detached_artifact = try updateAndRun(&other, &detached_source);
    defer detached_artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try other.runTask(detached_artifact.cells.items[2].id));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.table_mutation_error, other.taskFailure(detached_artifact.cells.items[2].id).?.tag);
    const rendered = try detached_source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Done| Keep false Remove true
        \\> doubled = concat tasks tasks
        \\> bad = table.insert doubled |Title Done| Extra false
    , rendered);
}

test "table.of results are read-only mutation targets" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> plans = table.of [{Name = "Free" Seats = 1}]
        \\> bad = table.insert plans [{Name = "Team" Seats = 25}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[1].id));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.table_mutation_error, workspace.taskFailure(artifact.cells.items[1].id).?.tag);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> plans = table.of [{Name = "Free" Seats = 1}]
        \\> bad = table.insert plans [{Name = "Team" Seats = 25}]
    , rendered);
}

test "insert through a filtered view appends to its base literal" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| Keep false Remove true
        \\> visible = tasks |> filter (not Done)
        \\> add = table.insert visible [{Title = "New" Done = false}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[2].id) == null);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Done| Keep false Remove true New false
        \\> visible = tasks |> filter (not Done)
        \\> add = table.insert visible [{Title = "New" Done = false}]
    , rendered);
}

test "a task batch composes tasks of different result types and discards results" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| A false
        \\> combo = task [(table.insert tasks [{Title = "B" Done = true}]) (task "feedback")]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[1].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[1].id) == null);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |Title Done| A false B true
        \\> combo = task [(table.insert tasks [{Title = "B" Done = true}]) (task "feedback")]
    , rendered);
}

test "bulk table update broadcasts a patch over selected rows" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 20 Cara 40
        \\> raise = table.update people (people |> filter Age >= 30) {Age = 50}
        \\> bad-field = table.update people (people |> filter Age >= 30) {Missing = 1}
        \\> bad-type = table.update people (people |> filter Age >= 30) {Age = "old"}
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[1].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[1].id) == null);
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> people = |Name Age| Alice 50 Bob 20 Cara 50
        \\> raise = table.update people (people |> filter Age >= 30) {Age = 50}
        \\> bad-field = table.update people (people |> filter Age >= 30) {Missing = 1}
        \\> bad-type = table.update people (people |> filter Age >= 30) {Age = "old"}
    , rendered);
}

test "a decorated literal header stays the base table for update and delete" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> stage = choice ["Wait" "Offered"]
        \\> kids = |Child (Stage |> stage) (Fee |> format.money "USD")| Ada Wait 10.50 Ben Wait 12.00 Cy Wait 9.25
        \\> offer = table.update kids (kids |> filter Child == "Ada") {Stage = "Offered" Fee = 11.00}
        \\> drop = table.delete kids (kids |> filter Child == "Ben")
        \\> narrowed = table.delete (kids |> filter Child == "Cy") (kids |> filter Child == "Cy")
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[2].id) == null);
    try workspace.runToIdle();
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[3].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[3].id) == null);
    try workspace.runToIdle();
    // A filtered view is a selector into the table, not the table: it names rows, never a target.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[4].id));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.table_mutation_error, workspace.taskFailure(artifact.cells.items[4].id).?.tag);
    try std.testing.expectEqualStrings(
        "the target must be the table itself, not a filtered or reshaped view of it",
        workspace.taskFailure(artifact.cells.items[4].id).?.description(),
    );
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> stage = choice ["Wait" "Offered"]
        \\> kids = |Child (Stage |> stage) (Fee |> format.money "USD")| Ada Offered 11.00 Cy Wait 9.25
        \\> offer = table.update kids (kids |> filter Child == "Ada") {Stage = "Offered" Fee = 11.00}
        \\> drop = table.delete kids (kids |> filter Child == "Ben")
        \\> narrowed = table.delete (kids |> filter Child == "Cy") (kids |> filter Child == "Cy")
    , rendered);
}

test "files provider: insert creates, update renames, delete removes workspace files" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    {
        const nested = try workspace.repo.createFile("docs/inner.txt", 0o100644);
        try nested.insert(0, "x");
    }
    const source = try addTestSource(&workspace,
        \\> listing = files.list ""
        \\> add = table.insert listing [{name = "made.txt"}]
        \\> bad-add = table.insert listing [{name = "no//name"}]
        \\> ren = table.update listing (listing |> filter name == "made.txt") {name = "kept.txt"}
        \\> del = table.delete listing (listing |> filter name == "kept.txt")
        \\> ren-dir = table.update listing (listing |> filter kind == "dir") {name = "moved"}
        \\> del-dir = table.delete listing (listing |> filter kind == "dir")
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.parse.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    // Insert creates the file and wakes the listing.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[1].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[1].id) == null);
    try std.testing.expect(try repoHasPath(&workspace, "made.txt"));
    try workspace.runToIdle();

    // A path with an unnamed folder segment rejects at the executor.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.table_mutation_error, workspace.taskFailure(artifact.cells.items[2].id).?.tag);

    // Updating the name column renames the file.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[3].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[3].id) == null);
    try std.testing.expect(!try repoHasPath(&workspace, "made.txt"));
    try std.testing.expect(try repoHasPath(&workspace, "kept.txt"));
    try workspace.runToIdle();

    // Deleting the selected row removes the file.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[4].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[4].id) == null);
    try std.testing.expect(!try repoHasPath(&workspace, "kept.txt"));
    try workspace.runToIdle();

    // A folder row is not one named resource: a rename has nothing to act on.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[5].id));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.table_mutation_error, workspace.taskFailure(artifact.cells.items[5].id).?.tag);
    try std.testing.expect(try repoHasPath(&workspace, "docs/inner.txt"));
    try workspace.runToIdle();

    // Deleting a folder row deletes the files under it: which is all the folder is.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[6].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[6].id) == null);
    try std.testing.expect(!try repoHasPath(&workspace, "docs/inner.txt"));
}

test "files provider: the host draft lane normalizes names and reports collisions" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    {
        const taken = try workspace.repo.createFile("taken.ki", 0o100644);
        try taken.insert(0, "x");
    }
    const source = try addTestSource(&workspace,
        \\> listing = files.list ""
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    const target = try workspace.runtime.scheduler.files.internPath("");
    const files_source = obj_mod.TableSource.files(target);
    var reason: []const u8 = "";

    // A bare name becomes a Kiki document; surrounding spaces are the input's, not the file's.
    var plan = (try workspace.authoring().planFilesInsertNames(files_source, &.{" draft "}, &reason)).?;
    defer plan.deinit(workspace.allocator);
    try std.testing.expectEqual(@as(usize, 1), plan.creates.len);
    try std.testing.expectEqualStrings("draft.ki", plan.creates[0]);

    // A suffixed name is taken literally, and collisions carry the executor's reason.
    try std.testing.expect(try workspace.authoring().planFilesInsertNames(files_source, &.{"taken"}, &reason) == null);
    try std.testing.expectEqualStrings("that file already exists", reason);

    // A path names the folders on the way: the file is created inside them, the Kiki suffix
    // judged on the leaf alone. Empty and dot segments are not names.
    var nested = (try workspace.authoring().planFilesInsertNames(files_source, &.{"v1.2/notes"}, &reason)).?;
    defer nested.deinit(workspace.allocator);
    try std.testing.expectEqualStrings("v1.2/notes.ki", nested.creates[0]);
    for ([_][]const u8{ "a//b", "/a", "a/", "a/../b" }) |bad| {
        try std.testing.expect(try workspace.authoring().planFilesInsertNames(files_source, &.{bad}, &reason) == null);
        try std.testing.expectEqualStrings("a file needs a name, with a name for each folder before it", reason);
    }
}

test "files provider: insert batch is checked against the derived insert row" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> listing = files.list ""
        \\> bad = table.insert listing [{name = "x.txt" path = "x.txt"}]
        \\> bad-update = table.update listing (listing |> filter kind == "file") {path = "y"}
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    // `path` is generated on insert and read-only on update: both cells diagnose.
    try std.testing.expectEqual(@as(usize, 2), artifact.check.?.diagnostics.items.len);
}

test "grid cell edit widens unannotated integer column to decimal while keeping annotated :int strict" {
    const decimal_mod = @import("../runtime/decimal.zig");
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> plain = |Name Hours|
        \\           Ana  7
        \\           Ben  6
        \\> pinned = |Name :int Hours|
        \\            Ana  7
        \\            Ben  6
        \\> plain
        \\> pinned
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const plain_cell = artifact.cells.items[2];
    const pinned_cell = artifact.cells.items[3];
    const plain_view = table_view.RuntimeTableView.init(&workspace.types, plain_cell.ty, workspace.cellValue(plain_cell.id).?).?;
    const pinned_view = table_view.RuntimeTableView.init(&workspace.types, pinned_cell.ty, workspace.cellValue(pinned_cell.id).?).?;

    try std.testing.expect(workspace.authoringFor(&artifact).canWidenTableColumnToDecimal(plain_view, 1));
    try std.testing.expect(!workspace.authoringFor(&artifact).canWidenTableColumnToDecimal(pinned_view, 1));

    const dec_6_5: source_codec.LiteralCellValue = .{ .decimal = try decimal_mod.parse("6.5") };
    const pinned_key = pinned_view.rowKey(1).?;
    try std.testing.expect((try workspace.authoringFor(&artifact).planTableCellEdit(pinned_view, pinned_key, 1, dec_6_5)) == null);

    const plain_key = plain_view.rowKey(1).?;
    var edit = (try workspace.authoringFor(&artifact).planTableCellEdit(plain_view, plain_key, 1, dec_6_5)).?;
    defer edit.deinit(workspace.allocator);
    try std.testing.expectEqualStrings("6.5", edit.content.replacement);
    try table_mutation.applyCellEdit(workspace.repo, &edit);

    var recompiled = try updateAndRun(&workspace, &source);
    defer recompiled.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), recompiled.check.?.diagnostics.items.len);
    const updated_cell = recompiled.cells.items[2];
    const updated_view = table_view.RuntimeTableView.init(&workspace.types, updated_cell.ty, workspace.cellValue(updated_cell.id).?).?;
    try std.testing.expectEqual(type_table.TypeId.decimal, updated_view.columnType(1));
}

test "replaceCell aligns multibyte UTF-8 and CJK cells by display width" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const doc =
        \\> t = |Item      Qty|
        \\       "abcd"    1
        \\       "efgh"    2
        \\> t
    ;
    const source = try addTestSource(&workspace, doc);
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(workspace.allocator);

    const cell = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, cell.ty, workspace.cellValue(cell.id).?).?;
    const key = view.rowKey(0).?;

    // `"日本"` has byte length 8, codepoint count 4, and display width 6 (matching `"abcd"` -> width 6).
    // Replacing `"abcd"` with `"日本"` must leave the trailing padding gap untouched.
    var edit = (try workspace.authoringFor(&artifact).planTableCellEdit(view, key, 0, .{ .text = "日本" })).?;
    defer edit.deinit(workspace.allocator);
    try std.testing.expectEqualStrings("\"日本\"", edit.content.replacement);
    try std.testing.expect(edit.pad == null);
}
